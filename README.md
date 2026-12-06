# TailscaleTray (`trayscale`) 2.1.0

A lightweight native macOS menu bar helper for the open-source `tailscale` CLI and `tailscaled` daemon, adding quick connection controls, Exit Node switching, and Taildrop file sending/auto-receiving.

## Scope & Requirements

- **Requirements**: macOS 13+ with Xcode Command Line Tools or Xcode (Swift 5.7+).
- **Open-source / headless `tailscaled` only**: Connects to an already running `tailscaled` Unix socket. Not intended for the official App Store or Standalone GUI Tailscale app.
- **Non-invasive installer**: Does not install or restart `tailscaled`, and does not modify socket permissions or network settings.
- **Protocol target**: Verified against official Tailscale `v1.106.3` LocalAPI and CLI contracts.

## Install with Homebrew (Recommended)

Make sure the open-source `tailscale` formula and daemon are installed and running, and grant your user operator permissions if you want Taildrop receive / settings controls without `sudo`:

```bash
brew install tailscale
sudo brew services start tailscale
sudo tailscale set --operator=$USER
```

Then install and start TailscaleTray from the Homebrew tap:

```bash
brew tap human30/tap
brew install trayscale
brew services start trayscale
```

Common Homebrew commands:

- Launch manually once: `trayscale`
- Upgrade to a new release: `brew upgrade trayscale && brew services restart trayscale`
- Stop background service: `brew services stop trayscale`

## Install from Source (Alternative)

```bash
git clone https://github.com/human30/trayscale.git
cd trayscale
bash install.sh
```

Do **not** run with `sudo`.

By default, `install.sh` compiles the Swift source locally, ad-hoc signs and verifies the app bundle, installs it to `~/Applications/TailscaleTray.app`, and launches it in the menu bar.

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
| `bash install.sh --build-only` | Build `dist/TailscaleTray.app` only (skips daemon check, launch, and login settings) |
| `bash install.sh --local` | Build and run from project `dist/` without changing user login settings |
| `bash install.sh --help` | Show all options |

Updates compile and verify the new bundle in a staging directory before gracefully stopping and backing up the previous version (`TailscaleTray.backup.<timestamp>.<rand>`). If replacement fails, the previous app and LaunchAgent are restored automatically.

## Features

### Sending Files (Taildrop)
- Drag and drop files from Finder onto the menu bar icon, or choose **Send Files via Taildrop** from the menu.
- Lists devices owned by your account (online peers first) and respects `TaildropTarget` availability reasons.
- Excludes folders (suggests zipping), symlinks, and unreadable/non-regular files while sending valid files in mixed drops.
- Supports IPv6 targets (`[IPv6]:`) and passes paths as individual arguments after `--` (never via shell interpolation).
- Up to 3 concurrent sends, each cancellable from the menu.

### Receiving Files (Taildrop)
- Auto-receive is enabled by default and can be toggled in the menu (persisted in `UserDefaults`).
- Default destination is `~/Downloads` (configurable via **Choose Download Folder…**).
- Uses a single cancellable LocalAPI long poll (`/localapi/v0/files/?waitsec=25`) instead of noisy CLI polling, and pauses during sleep.
- Uses `--conflict=rename` to avoid overwriting existing files, and backs off on repeated errors.

### Connection & Exit Nodes
- Toggle connection (`tailscale up` / `down`), pick Exit Nodes, and toggle **Allow Local LAN Access** independently without clobbering existing preferences.
- Streams daemon updates via `/localapi/v0/watch-ipn-bus?mask=22` and refreshes state in the background so opening the menu never blocks.

## Troubleshooting

Open **Installation Info…** (or **Check Connection & Permissions…** when an error is active) from the menu to inspect the active CLI path, socket path, download folder, backend state, and recent errors.

| Symptom | What to check |
|---|---|
| Socket not found | Ensure headless `tailscaled` is running and the socket path is correct |
| Status works, receive fails with HTTP 403 | Verify current user has daemon operator permissions (`/files/` requires write permission) |
| Settings changes rejected | Check operator permissions and daemon policy (do not run this app with `sudo`) |
| Saving to Downloads fails | Check macOS folder permissions, directory existence, write access, and disk space |
| Peer unavailable | Check Taildrop enablement, device ownership, and PeerAPI support |

## Source Layout & Testing

| File | Purpose |
|---|---|
| `TailscaleTray.swift` | AppKit menu bar UI, drag-and-drop, preferences, notifications, transfer state |
| `TailscaleCore.swift` | Models, Unix-socket LocalAPI client, NDJSON bus stream decoder, bounded subprocess executor |
| `install.sh` | Environment check, Swift compile, `.app` bundle creation, ad-hoc codesign, transactional install/backup |
| `script/build_and_run.sh` | Local dev build/run wrapper delegating to `install.sh --local` |
| `script/test.sh` | Shell syntax, mocked installer flow tests, and Swift core unit tests |
| `tests/CoreTests.swift` | JSON, stream framing, pipe draining, timeout, cancellation, and shutdown tests |
| `tests/install_test.py` | Mocked installer transaction, rollback, and option tests |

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

## References

- [Tailscale LocalClient — prefs, WaitingFiles, AwaitWaitingFiles](https://github.com/tailscale/tailscale/blob/v1.106.3/client/local/local.go)
- [Taildrop LocalAPI](https://github.com/tailscale/tailscale/blob/v1.106.3/feature/taildrop/localapi.go)
- [Taildrop CLI (`tailscale file`)](https://github.com/tailscale/tailscale/blob/v1.106.3/cmd/tailscale/cli/file.go)
- [Tailscale IPN bus constants](https://pkg.go.dev/tailscale.com@v1.106.3/ipn)
- [Tailscale `up` preference preservation](https://github.com/tailscale/tailscale/blob/v1.106.3/cmd/tailscale/cli/up.go)
