# Trayscale 3.2.0

A native macOS menu bar helper for the open-source `tailscale` CLI and `tailscaled` daemon. Control the connection, advertise this Mac as an Exit Node, send or automatically receive Taildrop files, and optionally enable **Managed Exit Routing** with a separate opt-in routing helper. [Managed Exit Routing setup, design, and validation](docs/managed-exit-routing.md)

## Scope & Requirements

- **Requirements**: macOS 13+ with Xcode Command Line Tools or Xcode (Swift 5.7+).
- **Open-source / headless `tailscaled` only**: Connects to an already running `tailscaled` Unix socket. Not intended for the official App Store or Standalone GUI Tailscale app.
- **Non-invasive installer**: Does not install or restart `tailscaled`, and does not modify socket permissions or network settings.
- **Optional routing service**: Both Homebrew and source builds bundle the separate routing helper and its scripts in `Trayscale.app/Contents/Resources/`; ordinary installation does not install or start the root service. Once explicitly installed and enabled, it manages a limited set of macOS routes while leaving the upstream daemon unchanged.
- **Protocol target**: Verified against official Tailscale `v1.106.3` LocalAPI and CLI contracts.

## What's new in 3.2.0

- **File Drawer** — Everything dropped on the menu bar icon goes into the File Drawer first, so closing the menu or a failed transfer no longer loses the selection. Choose a device to send right away, or collect files from different places and send them together. It also works without Taildrop as a place to keep files and drag them out later.
- **Drawer access** — While the drawer holds something, it is the first row in the menu and the icon shows the number of files. The row is hidden when the drawer is empty.
- **More kinds of drops** — Images and other content that is not saved as a file yet can be dropped too. Folders are sent as ZIP archives.

The routing helper is unchanged and does not need an update.

## What's new in 3.1.0

- **Taildrop** and **Taildrive** are now separate menus, replacing **Files**.
- **Taildrive** also lists folders that other devices share with this Mac. Click one to copy its address, or use its submenu to open it in Finder, mount it or eject it.
- Mounting uses the WebDAV support built into macOS, so it needs no extra software, password or keychain access.
- **Disconnect Tailscale** offers to eject mounted Taildrive folders first, because Finder can stop responding when their connection disappears.

The routing helper is unchanged and does not need an update.

## What's new in 3.0.0

- **Shorter menu** — The connected menu now has 10 rows instead of 19. **Devices** includes this Mac, **Files** brings sending, receiving and shared folders together, **Account** holds sign-in and account actions, and less common options are grouped in **Settings**. Every action from 2.8.0 is still available. Click the connection row to copy this Mac's Tailscale IP.
- **Prevent Sleep options** — Click **Prevent Sleep** to turn it on or off, or point at it to choose whether the Mac stays awake with the lid closed, keep the screen on so it does not lock while idle, or set a timer.
- **Automatic Exit Node** — Let Tailscale pick the best available Exit Node after the same checks as a manual selection.
- **Added settings** — Share folders with Taildrive, set the operator user and relay static endpoints, and remove saved accounts from this Mac.

The routing helper is unchanged and does not need an update.

## What's new in 2.8.0

- **Serve & Funnel** — Create, open, copy, turn off or reset Serve and Funnel endpoints from the menu. Making an endpoint public asks for confirmation. If your tailnet has not enabled the feature, Trayscale links to the approval page instead of reporting that the endpoint started.
- **More Tailscale settings** — Change Shields Up, Tailscale SSH, subnet routes, hostname, updates and other preferences without Terminal. Adding an account now warns that the current tailnet will disconnect.
- **Current status when the menu opens** — The menu waits up to 150 ms for a refresh before opening, then applies later results while no item is highlighted.
- **Prevent Sleep** — The setting stays on after Trayscale quits, so quitting now offers to turn it off. Trayscale also checks the current value first and skips the administrator prompt when nothing needs to change.
- **Routing helper uninstall** — Reinstalling the helper now starts with managed routing disabled. The helper itself is unchanged and does not need an update.

## What's new in 2.7.0

- **Closed-lid Prevent Sleep toggle** — Added a single-line **Prevent Sleep** menu item and right-click (or Control-click) toggle on the menu bar icon. Uses `pmset -a disablesleep 1/0` (trying passwordless `sudo -n` first, then falling back to macOS native administrator authentication) so processes stay alive even with the MacBook lid closed while display sleep and lock screen continue following macOS defaults.
- **High-contrast active icon** — When Prevent Sleep is active, the menu bar icon switches to a high-contrast emerald green readable in both Light and Dark mode while preserving all connection, Exit Node, warning, and Taildrop drag states.

## What's new in 2.6.0

- **Native Unix-socket LocalAPI** — Status, preferences, profiles, ping, Taildrop inbox long-polls, and IPN event streaming now talk directly to `tailscaled` over a bounded native HTTP/1.1 Unix-socket client instead of spawning `tailscale` or `curl` subprocesses. Both the app and the root routing helper authenticate LocalAPI connections with zero-fork latency and instant self-pipe cancellation; the root helper also verifies peer UID 0 via `getpeereid` after connecting.
- **Exit Node preflight & reliability** — Exit Node selection now checks live peer identity and pings before requesting fresh helper confirmation, preventing a slow ping from expiring or staling the route check, and rejects local-IP ping replies or self-IP collisions. Exit Nodes sort active and online peers first and show IPv4+IPv6 vs IPv4-only capability tooltips.
- **Routing helper hardening** — Network or tunnel changes during the write-ahead journal write now replan cleanly without clobbering healthy IPv4 status into an error backoff. Write-ahead journals are `fsync`-flushed before atomic rename, private file reads use `O_NOFOLLOW` + `fstat`, `PF_ROUTE` filters out ARP/host-clone chatter, IPv6 gateway/address checks reject loopback/multicast/mapped ranges, and `tailscale down` arms bounded route recovery. [Update the installed helper](docs/managed-exit-routing.md#install-and-enable) to get these changes.
- **Egress probes, lightweight idle & diagnostics** — Verify Egress IP probes IPv4 and IPv6 in parallel with HTTPS-only restrictions, clear IPv4-mapped fallback reporting, and expanded IANA IPv6 special-purpose exclusions (including RFC 9637 `3fff::/20`). Both the app and dormant helper suspend idle timers/subscriptions during sleep or disabled states, cache menu bar icons and SF Symbols, and add one-click copy buttons to Routing Details and Installation Info.

## What's new in 2.5.4

- **Exit Node selection** — Trayscale checks that the selected device responds, still owns the address and offers an IPv4 default route. If the account or selection changes during the check, the app leaves the current setting alone.
- **IPv4 recovery** — The routing helper waits for a usable IPv4 path during DHCP renewal and checks the gateway again before installing a default. Duplicate routes block selection. [Update the installed helper](docs/managed-exit-routing.md#install-and-enable) to get these changes.
- **Public IP checks** — Verify Egress IP rejects private, shared and invalid addresses returned by a probe.

## What's new in 2.5.3

- **Exit Node recovery** — Before clearing a selection, Trayscale checks that the helper has observed the current routes and that the selected peer has stayed the same. If recovery is unavailable, the selection stays in place and the menu explains how to enable the helper.
- **Verify Egress IP** — Changing the Exit Node or route coverage cancels an in-progress check. When a public address check fails, the result distinguishes that failure from the state of the installed routes.
- **IPv6 handoff** — When an active Exit Node moves from IPv4 Wi-Fi to a dual-stack connection, the helper can now prepare the physical IPv6 route even if `tailscaled` already has a direct default on its tunnel. The helper leaves that default in place. [Update the routing helper](docs/managed-exit-routing.md#install-and-enable) to use the fix.

## What's new in 2.5.2

- **Exit Nodes** — Check for conflicting IPv4 routes before selecting an exit. The helper resumes daemon queries after its three-second failure window. Rerun [the helper installer](docs/managed-exit-routing.md#install-and-enable) if you already use managed routing.
- **Menu** — Press ⌘R while the menu is open to refresh status. Device details load when you open a submenu, and account lookups run independently of connection updates.
- **Taildrop** — Confirm that the same device still belongs to your account before sending. Handle IPv6-only peers and back off if the daemon immediately returns an empty inbox.

## Install with Homebrew (Recommended)

Make sure the open-source `tailscale` formula and daemon are installed and running, and grant your user operator permissions if you want Taildrop receive / settings controls without `sudo`:

```bash
brew install tailscale
sudo brew services start tailscale
sudo tailscale set --operator=$USER
```

Then install and start Trayscale from the Homebrew tap:

```bash
brew tap human30/tap
brew install trayscale
brew services start trayscale
```

`human30/tap/trayscale` also bundles the optional **Managed Exit Routing** helper and its administrator install/uninstall scripts under `$(brew --prefix)/opt/trayscale/Trayscale.app/Contents/Resources/`. Installing or starting that root service remains optional and explicit. [Managed Exit Routing setup](docs/managed-exit-routing.md#install-and-enable)

Common Homebrew commands:

- Launch manually once: `trayscale`
- Upgrade to a new release: `brew upgrade trayscale && brew services restart trayscale`
- Stop background service: `brew services stop trayscale`

## Install from Universal DMG (GitHub Releases)

Download `Trayscale-<version>-universal.dmg` (Apple Silicon + Intel) from [GitHub Releases](https://github.com/human30/trayscale/releases), open it, and drag **Trayscale.app** into **Applications**.

Because release DMGs are ad-hoc signed rather than Apple-notarized, macOS Gatekeeper may warn on first launch after a browser download. If blocked, clear the quarantine attribute once:

```bash
xattr -dr com.apple.quarantine /Applications/Trayscale.app
```

You still need the open-source `tailscale` CLI and running `tailscaled` daemon exposing `/var/run/tailscaled.socket` (for example via Homebrew: `brew install tailscale && sudo brew services start tailscale && sudo tailscale set --operator=$USER`).

To install the optional Managed Exit Routing helper from a DMG install:

```bash
sudo /bin/bash "/Applications/Trayscale.app/Contents/Resources/install_route_helper.sh" \
  --uid "$(id -u)" \
  --socket /var/run/tailscaled.socket
```

## Install from Source (Alternative)

```bash
git clone https://github.com/human30/trayscale.git
cd trayscale
bash install.sh
```

Do **not** run with `sudo`.

By default, `install.sh` compiles the Swift source locally, ad-hoc signs and verifies the app bundle, installs it to `~/Applications/Trayscale.app`, and launches it in the menu bar. It also builds and signs the optional helper and places its administrator install/uninstall scripts in the app's `Contents/Resources`. Building or updating the app does not install or update the root service. Follow [Managed Exit Routing setup](docs/managed-exit-routing.md#install-and-enable) for that separate step.

If Command Line Tools are not installed yet:

```bash
xcode-select --install
```

### Specifying Custom Paths

Auto-detection checks `/opt/homebrew/bin/tailscale` and `/usr/local/bin/tailscale` for the CLI, and `/var/run/tailscaled.socket`, `/opt/homebrew/var/run/tailscaled.socket`, `/usr/local/var/run/tailscaled.socket` in order for the socket. You can override either explicitly:

```bash
bash install.sh \
  --tailscale /opt/homebrew/bin/tailscale \
  --socket /var/run/tailscaled.socket
```

Selected CLI and socket paths are recorded in the app bundle's `Info.plist`, and every CLI invocation passes `--socket=...` explicitly so status monitoring, settings, and transfers always talk to the same daemon.

### Installer Options

| Command | Behavior |
|---|---|
| `bash install.sh` | Install to `~/Applications` and launch; preserve existing login auto-start setting |
| `bash install.sh --no-launch` | Install without launching |
| `bash install.sh --login` | Install, launch, and enable auto-start on next macOS login via user LaunchAgent |
| `bash install.sh --no-login` | Remove this app's login LaunchAgent, then install and launch |
| `bash install.sh --login --no-launch` | Install and enable login auto-start without launching now |
| `bash install.sh --app-dir "$HOME/Applications"` | Install to a custom directory |
| `bash install.sh --build-only` | Build `dist/Trayscale.app` only (skips daemon check, launch, and login settings) |
| `bash install.sh --local` | Build and run from project `dist/` without changing user login settings |
| `bash install.sh --help` | Show all options |

Updates compile and sign the bundle in a temporary directory, then verify the staged copy on the destination volume before stopping and backing up the previous version (`Trayscale.backup.<timestamp>.<rand>`). If replacement or the launch request fails, the installer restores the previous app and LaunchAgent. Keep installed apps outside folders where synchronization software adds custom icons or changes files inside the signed bundle.

### Migrating from TailscaleTray

On first startup, Trayscale imports the Taildrop auto-receive setting and absolute download folder path from the legacy `TailscaleTray` app (`local.tailscaletray.app`). It copies each setting only if Trayscale has no value for it. Later launches use Trayscale's own preferences.

If TailscaleTray is running when Trayscale starts, Trayscale shows an alert, activates the legacy app, and exits before opening the shared Taildrop inbox. Quit TailscaleTray from its menu bar icon, then reopen Trayscale. The installer warns if it finds the legacy app in the installation directory or its user LaunchAgent. Remove the old app and `~/Library/LaunchAgents/local.tailscaletray.app.plist` to prevent a later login from starting both.

## Features

### Menu Bar Icon, Devices & Quick Actions
- Native 3×3 dot-matrix menu bar template icon (automatically adapts to macOS Light/Dark mode and shows Connected, Disconnected, Exit Node, Warning, and Taildrop Drop states) plus a bundled `AppIcon.icns` application icon.
- **Prevent Sleep**: click the row or right-click the menu bar icon to turn it on or off. Its submenu has these options:
  - **Stay Awake With Lid Closed** (on by default) changes the system setting `pmset disablesleep`. macOS may ask for an administrator, and the setting stays on after Trayscale quits. Without it, Trayscale only prevents idle sleep while the app is running.
  - **Keep Screen On (No Auto-Lock)** stops the display from turning off or locking while idle. Closing the lid or locking the Mac yourself still locks it.
  - **Turn Off Automatically** starts a timer from 30 minutes to 8 hours, or a custom time up to 7 days. Trayscale must be running when the timer ends. If your account needs a password to run `pmset`, the Mac stays awake with the lid closed until you approve the change.
- **Devices**: this Mac is listed first, with its Tailscale IPv4, IPv6, MagicDNS, STUN-observed public IP, home DERP region and an on-demand **Verify Egress IP…** check. Other devices are grouped into My Devices and Other Devices (online first) with OS, Direct vs DERP status, traffic counters, one-click copy, live LocalAPI **Ping**, **Open SSH in Terminal…**, and direct Taildrop send.
- **Serve & Funnel**: inspect live Tailscale Serve and Funnel endpoints directly via LocalAPI (`/localapi/v0/serve-config`), open HTTP/HTTPS endpoints in your browser, copy URLs/targets, turn off individual endpoints, reset all background configs, or create new background **Serve** (HTTPS, HTTP, TCP, TLS-Terminated TCP) and **Funnel** (ports 443, 8443, 10000) endpoints with a native macOS dialog (including file/folder browsing and PROXY protocol support).
- **Settings**: turn `--accept-routes`, `--accept-dns`, **Shields Up** and **Tailscale SSH Server** on or off. **Routes & Relay** holds advertised subnet routes, App Connector, the Peer Relay port and its static endpoints. **Device & Updates** holds the hostname, operator user, device posture, web client and update options. Refresh, event stream reconnect, installation info and the last notice are also here.
- **Account**: switch, add, rename, re-authenticate, log out of or remove accounts, and open the Tailscale Admin Console. Health warnings appear at the top level when `tailscaled` reports them.

### Sending Files (Taildrop)
- Drag and drop files or folders onto the menu bar icon, or choose a device under **Taildrop**.
- Lists devices owned by your account (online peers first) and respects `TaildropTarget` availability reasons.
- Files chosen under **Taildrop** exclude folders, symlinks and unreadable or non-regular files, and valid files in the same selection are still sent. Folders dropped on the icon or sent from the File Drawer are sent as ZIP archives.
- Supports IPv6 targets (`[IPv6]:`) and passes paths as individual arguments after `--` (never via shell interpolation).
- Up to 3 concurrent sends, each cancellable from the menu.

### File Drawer
- A drop on the icon is stored first, then a menu offers devices, **Send Entire Drawer**, **Keep in File Drawer** and **Don't Keep**. Closing the menu keeps the files. Hold Option while dropping to skip the menu.
- After a successful send from that menu, the files from that drop leave the drawer. They stay if the transfer fails or is cancelled. Files sent from the drawer itself stay until you remove them.
- Click **File Drawer** in the menu to open its window. Drop files into it, drag one or all of them out, preview them with Space, or remove them with Delete. Dragging out always copies.
- Saved files are remembered by location and are never moved or deleted. A file that is gone is dimmed. Content without a lasting file, such as an image from a browser or a file in a temporary folder, is copied to `~/Library/Application Support/Trayscale/File Drawer/`. Removing such a copy moves it to the Trash; a successful direct send deletes it.
- A dropped web address is not downloaded. Save the item as a file first.

### Receiving Files (Taildrop)
- Auto-receive is enabled by default and can be toggled in the menu (persisted in `UserDefaults`).
- Default destination is `~/Downloads` (configurable via **Taildrop → Choose Download Folder…**).
- Uses a single cancellable LocalAPI long poll (`/localapi/v0/files/?waitsec=25`) instead of noisy CLI polling, and pauses during sleep.
- Uses `--conflict=rename` to avoid overwriting existing files, and backs off on repeated errors.

### Shared Folders (Taildrive)
- **Taildrive** shows folders that other online devices share with this Mac, grouped by device. Click a folder to copy its address. Its submenu opens it in Finder, mounts it or ejects it, and a check mark shows that it is mounted. Mounted folders stay mounted after Trayscale quits and are not mounted again at login. The list is checked when you open the menu, at most once every 30 seconds.
- Folders shared by this Mac are listed below. Click one to copy the address for your other devices, or use its submenu to rename it or stop sharing.
- Your tailnet policy must allow this Mac to share or open folders, and it decides who can open each one. [Taildrive guide](https://tailscale.com/kb/1369/taildrive)

### Connection & Exit Nodes

- Use **Connect Tailscale** or **Disconnect Tailscale** to run `tailscale up` or `tailscale down`.
- **Advertise as Exit Node** lets other devices route traffic through this Mac. Open-source macOS `tailscaled` supports advertising. Enable the toggle, then approve the Mac as an Exit Node in the Tailscale admin console unless your tailnet policy approves it automatically. The menu shows **Pending Approval** while the daemon advertises a default route and reports that the Mac is not yet an Exit Node option. [Tailscale Exit Node guide](https://tailscale.com/docs/features/exit-nodes)
- **Client Exit Node switching is experimental.** Using another device as an Exit Node is not officially supported on open-source macOS `tailscaled`. First install and enable **Managed Exit Routing**, then select a peer. **Automatic (Best Available)** checks the device Tailscale recommends, then lets the daemon pick and later switch the Exit Node. Choose **None** to clear the selection once the helper reports active IPv4 routes. Direct CLI changes bypass this check and may interrupt internet access. [Client support request #1650](https://github.com/tailscale/tailscale/issues/1650) · [Default route issue #21395](https://github.com/tailscale/tailscale/issues/21395)
- **Managed Exit Routing** reports observed IPv4 and IPv6 routes separately. It preserves existing LAN and other more-specific routes; native LAN blocking is not provided. Brief interruptions and fallback to the physical connection are possible, and there is no kill switch or DNS-path verification. **Allow Local LAN Access** remains a daemon preference outside managed mode. [Routing behavior and limits](docs/managed-exit-routing.md#behavior-and-limits)
- Streams daemon updates via `/localapi/v0/watch-ipn-bus?mask=22` and refreshes state in the background so opening the menu never blocks.

## Troubleshooting

Open **Settings → Installation Info…**, or **Check Connection & Permissions…** at the top level when an error is active, to inspect the active CLI path, socket path, download folder, backend state, and recent errors.

| Symptom | What to check |
|---|---|
| Socket not found | Ensure headless `tailscaled` is running and the socket path is correct |
| Status works, receive fails with HTTP 403 | Verify current user has daemon operator permissions (`/files/` requires write permission) |
| Settings changes rejected | Check operator permissions and daemon policy (do not run this app with `sudo`) |
| Saving to Downloads fails | Check macOS folder permissions, directory existence, write access, and disk space |
| Peer unavailable | Check Taildrop enablement, device ownership, and PeerAPI support |
| Routing helper unavailable | Open **Exit Node → Managed Exit Routing → Routing Helper Setup…** and complete the separate administrator installation |
| Exit Node selected but routes not active | Read **Routing Details…**; selection is a daemon preference, while the helper separately verifies current routes |
| Routing helper rejects the daemon socket | The helper needs a root-owned socket with trusted parent directories, such as the normal `/var/run/tailscaled.socket`; a user-writable Homebrew directory is not a trust root |

## Source Layout & Testing

| File | Purpose |
|---|---|
| `Trayscale.swift` | AppKit menu bar UI, drag-and-drop, preferences, notifications, transfer state |
| `TrayscaleCore.swift` | Models, Unix-socket LocalAPI client, NDJSON bus stream decoder, bounded subprocess executor |
| `FileDrawer.swift` | File Drawer storage, dropped content, and its window |
| `RouteHelperClient.swift`, `RouteHelperProtocol.swift` | Bounded local helper protocol, peer checks, and menu-app requests |
| `RoutePolicy.swift` | Pure route planning, ownership rules, and crash-recovery policy |
| `TrayscaleRouteHelper.swift` | Privileged OS adapter, current-network observation, route reconciliation, and root-owned journal |
| `install.sh` | App/helper compilation, bundle creation and signing, transactional user-app install/backup |
| `script/install_route_helper.sh`, `script/uninstall_route_helper.sh` | Explicit administrator installation and safe removal of the separate routing service |
| `script/build_and_run.sh` | Local dev build/run wrapper delegating to `install.sh --local` |
| `script/test.sh` | Shell syntax, mocked installers, Swift core/policy tests, and macOS helper self-test |
| `tests/CoreTests.swift` | JSON, stream framing, pipe draining, timeout, cancellation, and shutdown tests |
| `tests/MenuTests.swift` | Native AppKit menu actions, device grouping, IPv6-only targets, and unavailable daemon states |
| `tests/install_test.py` | Mocked installer transaction, rollback, and option tests |
| `tests/RoutePolicyTests.swift` | Route conflicts, network transitions, ownership, injected outcomes, and journal recovery |
| `tests/route_helper_install_test.py` | Mocked privileged install/uninstall, config and path checks, rollback, and cleanup failures |

Run the test suite (does not contact a live `tailscaled` daemon):

```bash
bash script/test.sh
```

Build and verify locally in `dist/`:

```bash
bash script/build_and_run.sh --verify
```

Stream app logs (operation titles only; never logs paths, URLs, or CLI output):

```bash
bash script/build_and_run.sh --logs
```

Release DMGs are built on a Mac with `script/build_dmg.sh`; the [release workflow](.github/workflows/release.yml) is a manual alternative. GitHub Actions runs the tests, compiles and verifies the signed app/helper bundles, and checks `SHA256SUMS` on macOS 15 for pushes to `main` and `codex/**`, pull requests, and manual runs. It does not install the privileged service or modify system routes. [CI workflow](.github/workflows/ci.yml)

Passing those checks establishes build and fixture-test coverage. Actual traffic through an Exit Node, IPv6 coverage, DNS, sleep/wake, and Wi-Fi changes require the separate [real-network validation checklist](docs/managed-exit-routing.md#validation).

## License

Trayscale is available under the MIT License. [License text](LICENSE)

## References

- [Tailscale LocalClient — prefs, WaitingFiles, AwaitWaitingFiles](https://github.com/tailscale/tailscale/blob/v1.106.3/client/local/local.go)
- [Taildrop LocalAPI](https://github.com/tailscale/tailscale/blob/v1.106.3/feature/taildrop/localapi.go)
- [Taildrop CLI (`tailscale file`)](https://github.com/tailscale/tailscale/blob/v1.106.3/cmd/tailscale/cli/file.go)
- [Tailscale IPN bus constants](https://pkg.go.dev/tailscale.com@v1.106.3/ipn)
- [Tailscale `up` preference preservation](https://github.com/tailscale/tailscale/blob/v1.106.3/cmd/tailscale/cli/up.go)
- [Managed Exit Routing design and primary-source references](docs/managed-exit-routing.md#references)
