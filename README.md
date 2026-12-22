# Trayscale 3.2.0

**English** · [한국어](README.ko.md)

A fast, native macOS menu bar app for open-source `tailscale` CLI and headless `tailscaled` (macOS 13+).  
Manage connections, **File Drawer & Taildrop**, **Taildrive**, **Serve & Funnel**, **Prevent Sleep**, and opt-in **Managed Exit Routing** — without leaving the menu bar or patching `tailscaled`.

![Trayscale 3.2.0 Menu Bar and File Drawer Overview](docs/images/hero-overview.png)

> Built specifically for headless open-source `tailscaled` (e.g. Homebrew) over its Unix socket — not the official App Store / Standalone GUI app. Verified against Tailscale `v1.106.3` LocalAPI & CLI.

---

## Quick Install

Make sure open-source `tailscale` is running and your user has operator access:

```bash
brew install tailscale
sudo brew services start tailscale
sudo tailscale set --operator=$USER
```

Install and start Trayscale via Homebrew:

```bash
brew tap human30/tap
brew install trayscale
brew services start trayscale
```

<details>
<summary><b>Other install options (Universal DMG, Source build, Custom paths, Legacy migration)</b></summary>

### Universal DMG (GitHub Releases)
Download `Trayscale-<version>-universal.dmg` (Apple Silicon + Intel) from [GitHub Releases](https://github.com/human30/trayscale/releases) and drag **Trayscale.app** to **Applications**. Because release DMGs are ad-hoc signed, clear quarantine once if macOS Gatekeeper warns:

```bash
xattr -dr com.apple.quarantine /Applications/Trayscale.app
```

### Build from Source (do not run with `sudo`)
```bash
git clone https://github.com/human30/trayscale.git
cd trayscale
bash install.sh
```
Custom paths (recorded in `Info.plist` and passed via `--socket=...` on every CLI call):
```bash
bash install.sh --tailscale /opt/homebrew/bin/tailscale --socket /var/run/tailscaled.socket
```
Useful flags: `--login` (auto-start via LaunchAgent), `--no-launch`, `--app-dir`, `--build-only`, `--local`, `--help`.

### Common Homebrew commands
- Launch once: `trayscale` · Upgrade: `brew upgrade trayscale && brew services restart trayscale` · Stop: `brew services stop trayscale`

### Migrating from legacy `TailscaleTray`
On first launch, Trayscale imports your Taildrop auto-receive preference and download folder from `local.tailscaletray.app`. Quit `TailscaleTray` before opening Trayscale so both apps do not read the same inbox.

</details>

---

## Menu Bar at a Glance

![Menu Bar Icon States](docs/images/menubar-icons.png)

- **Left-click**: Open the compact menu (waits up to 150 ms for a fresh native LocalAPI snapshot so it opens instantly without blocking).
- **Right-click** (or `Control`-click): Instant **Prevent Sleep** toggle (icon turns emerald green in both Light and Dark mode).
- **Drag & Drop onto icon**: Stage files, folders, or browser images into the **File Drawer** and pop up quick-send devices.

---

## File Drawer & Taildrop

![File Drawer and Taildrop Workflow](docs/images/file-drawer-workflow.png)

### How File Drawer works (New in 3.2.0)
- **Drop-first safety**: Anything dropped onto the menu bar icon enters the File Drawer *before* the quick-send menu opens — closing the menu or a failed transfer never loses your selection. Hold **`⌥ Option`** while dropping to collect quietly without opening the menu.
- **Originals stay untouched**: Saved files and folders are tracked by path + macOS bookmark (even if renamed or moved) and are never moved or deleted.
- **Unsaved content is copied safely**: Images dragged from a browser, app-promised files (`NSFilePromiseReceiver`), or files from temporary folders are saved under `~/Library/Application Support/Trayscale/File Drawer/Copies/`. Clearing moves copies to the Trash; a direct send deletes them after success.
- **Folders zip automatically**: Dropping or sending a folder compresses it on the fly via macOS `ditto` into a temporary ZIP archive before Taildrop sends it.
- **Useful even without Taildrop**: Click **File Drawer** (first menu row whenever non-empty) to open the floating window, preview with **`Space`** (Quick Look), remove with **`Delete`**, or drag one file — or **`⠿ Drag all`** — out into any app (always copies).

### How Taildrop works
- **Sending**: Up to **3 concurrent transfers** (each cancellable under **Active Transfers**). Re-verifies device ownership right before sending and supports IPv6 targets (`[IPv6]:`) with `--` argument separation.
- **Auto-Receiving**: Enabled by default (`~/Downloads`, changeable via **Choose Download Folder…**). Uses a single cancellable Unix-socket LocalAPI long-poll (`/localapi/v0/files/?waitsec=25`), saves via `tailscale file get --conflict=rename` so existing files are never overwritten, pauses while asleep, and backs off cleanly on errors.

---

## Exit Node & Managed Exit Routing

![Exit Node and Managed Exit Routing Menu](docs/images/exit-node-menu.png)

### Advertising vs. Using an Exit Node
- **Advertise as Exit Node**: Built into open-source macOS `tailscaled`. Toggle it on and approve the Mac in your Tailscale Admin Console (**Pending Approval** appears until approved).
- **Using another device as an Exit Node** *(experimental)*: Open-source macOS `tailscaled` does not officially manage macOS client exit routes ([Issue #1650](https://github.com/tailscale/tailscale/issues/1650)), and clearing an Exit Node via CLI can drop your default route ([Issue #21395](https://github.com/tailscale/tailscale/issues/21395)). Trayscale solves this with an **opt-in** helper service while leaving `tailscaled` completely stock.

### How Managed Exit Routing is implemented

![Managed Exit Routing Architecture](docs/images/exit-node-architecture.png)

1. **Narrow privilege boundary**: `Trayscale.app` always runs as a regular user. The separate root LaunchDaemon (`local.trayscale.routing`) accepts only 4 verbs (`status`, `enable`, `disable`, `reconcile`) over `/var/run/trayscale-routing/control.sock` — never shell commands, paths, or gateways. It verifies both caller UID and root `tailscaled` via `getpeereid()`.
2. **Split-route priority + Darwin underlay**:
   - Reads the live kernel routing table directly via `sysctl(NET_RT_DUMP2)` and watches IPN events, `SystemConfiguration`, `IOKit` sleep/wake, and filtered `PF_ROUTE` updates.
   - Installs an **interface-scoped physical default** (`en0`) so `tailscaled`'s Darwin-bound transport sockets keep reaching DERP/peers without fragile endpoint IP lists.
   - Installs `RTF_PROTO2`-marked **split defaults** (`0.0.0.0/1` + `128.0.0.0/1`, plus `::/1` + `8000::/1` when a valid physical IPv6 path exists) onto the live Tailscale `utunX`. More-specific **LAN routes stay intact** automatically by longest-prefix match.
3. **Preflight & fail-open recovery**:
   - Before switching (manual or **Automatic (Best Available)**), Trayscale verifies peer identity, runs a **3-second LocalAPI disco ping**, and waits for a fresh helper check.
   - Every owned route is journaled to an `fsync`-flushed `state.json`. Before clearing an Exit Node (`None`), Trayscale checks that active recovery is ready; on clear, `tailscale down`, disable, or crash recovery, the helper restores any missing unscoped physical default from fresh `SystemConfiguration` state before removing its owned routes.
   - *Note*: Fail-open prioritizes keeping internet connectivity (not a kill switch). Use **Verify Egress IP…** to confirm your actual external IPv4/IPv6.

**One-time helper setup** (optional — only needed to use other devices as Exit Nodes):

```bash
sudo /bin/bash "$(brew --prefix)/opt/trayscale/Trayscale.app/Contents/Resources/install_route_helper.sh" \
  --uid "$(id -u)" \
  --socket /var/run/tailscaled.socket
```

Then enable **Exit Node → Managed Exit Routing → Enable Managed Exit Routing**. See [Managed Exit Routing deep dive & uninstall guide](docs/managed-exit-routing.md) for full behavior, limits, and validation checklist.

---

## Taildrive & Serve / Funnel

![Taildrive and Serve & Funnel UI](docs/images/taildrive-and-serve.png)

- **Taildrive (Shared Folders)**
  - Lists folders shared by other online devices (grouped by machine, refreshed on menu open at most once every 30s) alongside folders shared by this Mac.
  - **Click** a folder to copy its WebDAV address, or open its submenu to **Open in Finder**, **Mount**, or **Eject** using macOS's built-in NetFS WebDAV guest mount (no third-party client, password, or Keychain prompt).
  - **Disconnect Tailscale** offers to eject mounted Taildrive volumes first so Finder does not hang.
- **Serve & Funnel**
  - Reads live configs directly from `/localapi/v0/serve-config` (separating public **Funnel** and private **Serve**, plus foreground CLI sessions).
  - Create new background **Serve** (HTTPS, HTTP, TCP, TLS-Terminated TCP) or **Funnel** (ports `443`, `8443`, `10000`) endpoints in a native macOS dialog with file/folder picker and PROXY protocol support.
  - Asks for explicit confirmation before making a Funnel public, and opens the Tailscale approval page if your tailnet hasn't enabled the feature yet.

---

## Devices, Prevent Sleep & Settings

![Devices, Prevent Sleep, and Settings Menus](docs/images/devices-sleep-settings.png)

- **Devices**: Click any row (or the top `Connected · IP` row) to copy its Tailscale IP. Expand a device for OS, Direct vs. DERP relay, Rx/Tx traffic, live LocalAPI **Ping**, **Open SSH in Terminal…**, direct **Taildrop**, or **Verify Egress IP…** (parallel HTTPS IPv4/IPv6 probe).
- **Prevent Sleep**: Click the row or right-click the menu bar icon to toggle. Hover for options:
  - **Stay Awake With Lid Closed** (`pmset disablesleep`, tries passwordless `sudo -n` first, then macOS admin dialog; quitting prompts to turn it off).
  - **Keep Screen On (No Auto-Lock)** (IOKit display assertion while idle).
  - **Turn Off Automatically**: 30 min – 8 hours or custom duration up to 7 days.
- **Settings & Account**: Toggle `--accept-routes`, `--accept-dns`, **Shields Up**, **Tailscale SSH Server**, advertised subnets, App Connector, Peer Relay port/endpoints, hostname, operator user, Web Client (`:5252`), and multi-account switch/add/rename/re-auth/remove — all without Terminal.
- **Zero-fork native LocalAPI**: Talks directly to `tailscaled` over Unix-socket HTTP/1.1 with real-time `/localapi/v0/watch-ipn-bus?mask=22` event streaming and near-zero idle overhead (timers pause on sleep). Press **`⌘R`** while the menu is open to force-refresh.

---

<details>
<summary><b>Release History (3.2.0 → 2.5.2)</b></summary>

- **3.2.0**: **File Drawer** (drop-first staging, floating panel, Quick Look, drag-out copies, auto-ZIP folders, browser images & promised files, menu bar item count badge).
- **3.1.0**: Split **Taildrop** & **Taildrive** menus; browse & natively mount/eject remote Taildrive folders in Finder via macOS WebDAV; safe eject prompt on disconnect.
- **3.0.0**: Compact 10-row menu; **Prevent Sleep** lid/display/timer options; **Automatic (Best Available)** Exit Node; Taildrive sharing, operator, relay endpoints, account removal.
- **2.8.0**: **Serve & Funnel** submenu & native dialog; expanded Tailscale Settings; 150 ms fresh menu open; Prevent Sleep quit prompt.
- **2.7.0**: Closed-lid **Prevent Sleep** toggle & right-click menu bar shortcut with emerald green icon.
- **2.6.0**: Native Unix-socket LocalAPI (zero `curl`/CLI polling forks), hardened Exit Node preflight & helper (`fsync` journal, `getpeereid` UID 0 check, filtered `PF_ROUTE`), parallel IPv4/IPv6 egress check.
- **2.5.2 – 2.5.4**: Live Exit Node verification, guarded route recovery on clear, IPv6 dual-stack handoff, `⌘R` refresh.

*(The routing helper binary is unchanged since v2.7.0 — updating from 2.7.0+ does not require reinstalling the helper.)*

</details>

<details>
<summary><b>Troubleshooting</b></summary>

Open **Settings → Installation Info…** (or **Check Connection & Permissions…** when an error is active) for one-click copyable diagnostics.

| Symptom | What to check |
|---|---|
| Socket not found | Ensure headless `tailscaled` is running (`sudo brew services start tailscale`) and check the socket path |
| Receive fails with HTTP 403 | Grant operator access: `sudo tailscale set --operator=$USER` (never run Trayscale with `sudo`) |
| Routing helper unavailable | Run the helper command shown in **Exit Node → Managed Exit Routing → Routing Helper Setup…** |
| Helper rejects daemon socket | Socket must be root-owned in a trusted directory such as `/var/run/tailscaled.socket` |
| Exit Node selected, routes inactive | Open **Routing Details…** to inspect separate IPv4/IPv6 status, conflicts, or DNS advisories |

</details>

<details>
<summary><b>Source Layout, Testing & References</b></summary>

| File | Role |
|---|---|
| `Trayscale.swift` | Native AppKit menu bar UI, menus, Prevent Sleep, Taildrop/Taildrive/Serve actions |
| `TrayscaleCore.swift` | Unix-socket HTTP/1.1 LocalAPI client, NDJSON IPN stream decoder, bounded subprocess runner |
| `FileDrawer.swift` | File Drawer persistence, bookmarks/copies, folder ZIP helper, floating panel |
| `RoutePolicy.swift`, `TrayscaleRouteHelper.swift` | Pure route planning, crash-recovery policy, privileged macOS RIB/SC/IOKit adapter |
| `RouteHelperProtocol.swift`, `RouteHelperClient.swift` | Narrow 4-verb IPC protocol & client |
| `install.sh`, `script/*.sh`, `tests/*` | Transactional installer, helper scripts, DMG builder, core/menu/policy/installer test suites |

Run all local tests (never touches a live `tailscaled` daemon or system routes):
```bash
bash script/test.sh
```
Build & verify locally: `bash script/build_and_run.sh --verify` · Stream logs: `bash script/build_and_run.sh --logs`

**References**: [Tailscale LocalClient](https://github.com/tailscale/tailscale/blob/v1.106.3/client/local/local.go) · [Taildrop LocalAPI](https://github.com/tailscale/tailscale/blob/v1.106.3/feature/taildrop/localapi.go) · [Taildrive](https://tailscale.com/kb/1369/taildrive) · [Managed Exit Routing Design](docs/managed-exit-routing.md)

</details>

## License

MIT License — see [LICENSE](LICENSE).
