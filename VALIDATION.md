# Trayscale v3.2.0 validation

Verified on December 22, 2026, on arm64 macOS 27.3 with Tailscale 1.106.7. The release DMG was built on the same Mac.

- `bash script/test.sh`, `bash install.sh --build-only` and `bash script/build_dmg.sh` passed. New checks cover saved files, folders, temporary files, image data, web addresses, restarts, renamed originals, a lost or damaged list, ZIP archives, the menus and removal.
- The app's send code ran against live device status with a stand-in for `tailscale file cp`, so nothing was sent. Files stayed in the drawer after a failed and a cancelled transfer, only the files from that drop left it after a successful one, and originals were unchanged.
- The drawer window was rendered in Light and Dark mode with a missing file, a folder, images and a long name.

Not exercised: drops from real browsers and the screenshot preview, receiving a promised file (macOS allows it only during a real drag), dragging files out of the drawer window, and sending drawer files to a physical device.

---

# Trayscale v3.1.0 validation

Verified on December 22, 2026, on arm64 macOS 27.3 with Tailscale 1.106.7. The release DMG was built and tested on the same Mac.

- `bash script/test.sh`, `bash install.sh --build-only` and `bash script/build_dmg.sh` passed.
- The Taildrive lookup ran against a live tailnet and found three available devices. None of them shared a folder with this Mac.
- The app's lookup, mount and eject code ran against the Taildrive server code from Tailscale 1.106.3 on this Mac. A read-write folder with a space in its name and a read-only folder were listed, mounted, shown as mounted and ejected. Mounting twice, a missing folder and a device that disappeared while mounted were also covered.
- No keychain, password or network volume prompt appeared in the system log during those runs.

Not exercised: mounting a folder from another physical device, and ejecting folders through the Disconnect Tailscale prompt.

---

# Trayscale v3.0.0 validation

Verified on December 22, 2026, on arm64 macOS 27.3 with Tailscale 1.106.7.

- `bash script/test.sh` and `bash install.sh --build-only` passed. New fixtures cover the menu layout, timer input, relay endpoints, operator and shared folder names, and automatic Exit Node checks.
- An automated comparison of menu actions found all 52 actions from 2.8.0 in the new menu, plus 9 new ones.
- The production menu code opened against the live daemon and listed current devices, Exit Nodes, Serve endpoints, accounts and shared folders.
- Prevent Sleep changed the live system setting in both directions. The lid option, screen option and timer were checked against `pmset`, and the timer turned the setting off when it expired. This account can run `pmset` without a password, so the administrator prompt was not exercised.

Not exercised on a live system: physically closing the lid, idle screen locking, automatic Exit Node selection, creating or changing Taildrive shares, changing the operator or relay endpoints, and removing an account.

---

# Trayscale v2.8.0 validation

Verified on December 22, 2026, on arm64 macOS 27.3 with Tailscale 1.106.7. No separate record was kept for v2.7.0.

- `bash script/test.sh` and `bash install.sh --build-only` passed. New fixtures cover approval links in CLI output, confirmation of started endpoints, updates to an open menu, and clearing the saved routing setting on uninstall.
- The production menu code ran in a temporary test app against the live daemon. The menu opened within 100 ms showing the current connection and Serve state. While it stayed open, a simulated daemon loss and the following live refresh both updated the visible rows.
- Read-only LocalAPI calls for status, preferences, profiles, the inbox and the Serve configuration succeeded, as did a peer ping and a routing helper status request.

Not exercised on a live system: starting or stopping Serve and Funnel endpoints, the tailnet approval flow, adding an account, logging out, changing the expanded settings, toggling Prevent Sleep, the quit prompt, and uninstalling or reinstalling the routing helper.

---

# Trayscale v2.6.0 validation

## Native LocalAPI transport, preflight ordering, lightweight idle architecture, and invariant fuzzing

- Local `AF_UNIX` HTTP/1.1 fixture tests in `tests/CoreTests.swift` verify chunked transfer decoding (including bytewise framing, chunk extensions, split JSON across chunks, trailers, and 200 deterministic randomized fragmentation trials), `100 Continue` interim responses, `Content-Length` framing, HTTP request/response smuggling rejection (`Transfer-Encoding` + `Content-Length` and duplicate `Transfer-Encoding`), HTTP 403 JSON redaction, strict monotonic timeouts, self-pipe cancellation of blocked long-polls, `requireRootPeer` rejection of non-root socket peers, and live streaming through `TailscaleBusWatcher`.
- IP validation fixtures additionally verify IPv6 canonicalization, RFC 9637 (`3fff::/20`), RFC 5180 (`2001:2::/48`), and ORCHID/ORCHIDv2 (`2001:10::/28`, `2001:20::/28`) exclusions, malformed MagicDNS SSH fallback, `PingResult.isLocalIP`, and canonical duplicate-IP Taildrop recipient rejection.
- Route policy verification in `tests/RoutePolicyTests.swift` covers all 625 IPv4 slot combinations plus 500 deterministic randomized multi-step chaos scenarios (6,000 state transitions across physical handoffs, tunnel renumbering, foreign/unusable/duplicate injections, simulated timeouts, and clean teardown), asserting zero safety invariant violations.
- AppKit menu fixtures in `tests/MenuTests.swift` verify `ExitChoice.prepare` executes fail-fast identity and preference validation plus ping before requesting fresh helper confirmation, rejects local-IP and negative-latency pings and self-IP collisions, accepts canonicalized IPv6 ping replies, cancels egress checks on disconnect, sorts Exit Nodes active/online first, shows capability tooltips, and handles empty Exit Node lists.
- Helper self-tests (`TrayscaleRouteHelper --self-test`) verify `PF_ROUTE` message filtering (suppressing host/ARP/cloned chatter while waking on route, interface, address, or truncated records), binary `rt_msghdr2` RIB parser truncation and corruption bounds across all byte cut points and malformed headers/netmasks, strict physical IPv6 address and gateway classification, monotonic `observationSequence` reconciliation checks alongside v2.4 wire compatibility, and `fsync`-flushed `atomicWrite` / `O_NOFOLLOW` `fstat` private reads.
- Live end-to-end checks on arm64 macOS 27.3 (`26C62`) with the live v2.6.0 `Trayscale.app` running in the menu bar, stock root-owned `tailscaled` 1.106.7 (`/var/run/tailscaled.socket`), and the installed v2.5.4 routing helper (`/var/run/trayscale-routing/control.sock`):
  - **App footprint & lifecycle**: Live v2.6.0 `Trayscale.app` ran with **0 child processes** (vs 2 persistent/cyclic `curl` children in v2.5.4), only 2 native Unix sockets (`watch-ipn-bus` and `files/?waitsec=25`), 0.0% idle CPU, 0 FD leaks across all live routing transitions (`31 -> 30` open FDs), and exited instantaneously on graceful quit.
  - **Live Exit Node E2E lifecycle** (via v2.6.0 `ExitChoice.prepare`, `ExitClearPlan.prepare`, `RouteHelperClient`, and parallel `checkEgressIP`):
    - Enable Managed Exit Routing reached `phase=ready` in 300 ms with 0 routes installed.
    - Selecting remote Exit Node #1 converged in 874 ms (`phase=partial`, 3 managed IPv4 routes, external IPv4 changed, LAN gateway `192.168.0.1` stayed directly reachable, Tailscale global DNS resolver observed, no spurious routing advice).
    - Hot-switching to remote Exit Node #2 converged in 480 ms with a distinct external IPv4 from both baseline and Exit Node #1.
    - Clearing the Exit Node (`#21395` recovery) converged in 845 ms (`phase=ready`, 0 managed routes, unscoped `en0` default intact, original baseline external IPv4 restored).
    - Disabling Managed Exit Routing reached `phase=disabled` in 254 ms with 0 leftover routes and original baseline preferences/connectivity restored.
  - **LocalAPI & kernel read-only benchmarks**: 100x sequential `status` (p50 0.46 ms) and `prefs` (p50 0.11 ms), 20x5 concurrent mixed LocalAPI calls (100 calls in 4.9 ms, 0 errors, 0 FD leaks), live `waitsec=25` self-pipe cancellation, 10x rapid live `TailscaleBusWatcher` reconnects with `requireRootPeer: true` (stop in 0.002 ms), 4/4 live IPv4 & IPv6 disco pings, parallel `checkEgressIP` (0.52 s, accurately classifying IPv4-mapped IPv6 fallback), 100x live `sysctl(NET_RT_DUMP2)` dumps (p50 0.415 ms), live 1 s `PF_ROUTE` observation (3/3 idle kernel messages filtered out), and 100x warm cached AppKit menu rebuilds (0.347 ms avg).
- `bash script/test.sh`, `bash install.sh --build-only`, Universal DMG build (`bash script/build_dmg.sh` for `arm64 + x86_64`), read-only DMG mount inspection, `codesign --verify --strict`, `hdiutil verify`, `plutil -lint`, zero-warning Swift 5 compilation, zero-Hangul audit, and `shasum -a 256 -c SHA256SUMS` all passed. Privileged `sudo` helper upgrade to v2.6.0, dual-stack physical IPv6 handoff, and sleep/wake cycles remain to be exercised with administrator privileges.

---

# Trayscale v2.5.4 validation

## IPv4 selection and recovery

- The automated route suite checks 625 combinations of a normal default, a scoped default and the two IPv4 half routes, each before and after selection. Each slot can be empty, correct, unusable, duplicated or occupied by a different route. The previous policy failed 65 combinations. The new checks also cover DHCP, IPv6 returning before IPv4, stale menu actions, address reassignment and malformed public IP responses. Address fixtures follow the [IANA IPv4 registry](https://www.iana.org/assignments/iana-ipv4-special-registry/iana-ipv4-special-registry.xhtml).
- An isolated ARM64 Linux VM with no host network adapter ran a private Headscale control plane, three Tailscale 1.106.6 daemons in separate network namespaces, a DNS server and two HTTP destinations. A kernel tunnel client switched between two userspace exits and direct access 150 times. Each step checked both IPv4 halves, DNS, route state and the SHA-256 of a 4 MiB file. Five client link interruptions, three exit outages with failover and three client daemon restarts also recovered. These destinations were inside the lab.
- The AppKit selection and clear actions ran against the guest through a serial bridge with a simulated helper response. During an outage the target still appeared online. The failed ping prevented the setting change, and traffic continued through the previous exit. After reconnection the menu switched exits and cleared the selection successfully.
- A separate adapter passed Linux routing snapshots to the production Swift route policy and journal logic. It mapped an interface-specific routing table to the scoped default and applied each action inside the guest. After removing the normal IPv4 default on deselection, all 12 trials restored direct access. Six trials withheld the physical path for the first cleanup pass to simulate delayed configuration. This exercises policy decisions on live traffic. Darwin route mutation and the exact upstream macOS failure remain outside this simulation.
- On the Mac, ten read-only kernel and SystemConfiguration snapshots passed preflight. The new peer checks passed against four online IPv4 exits with a simulated ready helper. The native egress probe returned a global IPv4 address. The Mac stayed on its existing Wi-Fi with no Exit Node selected and managed routing disabled. No new physical IPv6 handoff was attempted.

---

# Trayscale v2.5.3 validation

## Physical handoff

A Wi-Fi connection with IPv4 only switched to an iPhone USB connection with IPv4 and IPv6. Both public IP probes succeeded on the initial USB connection. With an Exit Node already selected, the stock daemon retained a static, direct IPv6 default on the active tunnel. Version 2.5.2 reported a conflict and failed to prepare the scoped IPv6 path. The new tests reproduce this handoff, check the kernel link index and exercise failure, deselection and reverse handoff paths.

## Installed 2.5.3 routing helper

- During the Wi-Fi to iPhone USB handoff with an exit already selected, the helper preserved the daemon's direct IPv6 default. Kernel queries showed two tunnel splits and one interface-scoped physical default per family. Clearing removed all six marked routes. Reselecting and returning to IPv4 Wi-Fi kept the exit selected and removed the three marked IPv6 routes.
- Subsequent USB connections reached the phone's IPv6 gateway but timed out on external HTTPS even with managed routing disabled and no exit selected. The phone's Wi-Fi hotspot provided working external IPv4 and IPv6. Both original external addresses returned after managed exit removal.
- Three Linux exits and one Windows exit changed external IPv4 on the hotspot. IPv6 ping to the Tailscale address of each exit succeeded. External IPv6 HTTPS failed through all four. The same external IPv6 limitation appeared with the stock daemon's tunnel default and zero helper-managed routes on the original Wi-Fi. These results do not establish where external IPv6 failed.
- In that stock-daemon comparison, ordinary connectivity failed to recover after clearing the selection outside Trayscale with the helper disabled. The Mac was restarted. The live connection, empty exit selection and zero managed routes were verified afterward. Do not repeat this control on a working connection.

## Menu safeguards after the comparison

AppKit fixtures cover disabled and stale helper states, a selection changing during preparation, and attempts to clear when the daemon already has no selection. The updated app requires fresh helper confirmation before issuing a clear. The tests simulate failures without reproducing the live outage.

## Additional v2.5.2 live checks

- A Mac slept for 35 seconds and woke using a one-time scheduled alarm. Kernel sleep and wake timestamps and the helper's IOKit notification confirmed the transition. The app, daemon and helper processes survived. The event stream and inbox poll reopened, the helper returned to ready, public IPv4 worked, and the original configuration was restored.
- A private test network connected a macOS userspace daemon and a separate ARM64 Linux VM. The app's actual file selection, send, manual receive and automatic receive code ran against a real Tailscale socket. The Linux guest used the official CLI. No production device tags or account policies changed.
- SHA-256 matched in both directions for a zero-byte file, a text file with a Korean filename and spaces, and a 2 MiB plus 271 byte binary. An independent 512 KiB guest file also matched. A pre-existing file survived a name collision. Two successive batches of three files drained automatically, including a batch addressed using the peer's Tailscale IPv6 address.

---

# Trayscale v2.5.2 validation

Verified on an Apple Silicon Mac running macOS 27.3 with the open-source Tailscale CLI 1.106.7. All addresses and device identifiers are omitted.

- Local tests include real AppKit menu construction with fixture data, coalesced status updates, peer identity checks, bounded event parsing, route preflight and recovery, and rollback of a rejected launch request.
- The signed 2.5.2 routing helper upgraded in place with its existing configuration. With managed routing initially disabled, enabling it reached ready without adding routes.
- Two online Linux Exit Nodes responded to Tailscale ping. Selection and switching each installed two marked IPv4 splits and a scoped default. The external IPv4 address changed on both transitions. The helper reported partial coverage with no physical IPv6 path.
- Clearing the selection removed all three marked IPv4 routes. The physical default, external IPv4 address, original daemon preferences and disabled helper state were verified after cleanup.
- The Swift client read live status, preferences, profiles and the empty inbox. Helper IPC, repeated IPN stream reconnects and a LocalAPI ping returned successfully.

No physical dual-stack handover, sleep/wake or real peer-to-peer file delivery is claimed. A simulated deadline exercises the hung-daemon policy without suspending the system daemon.

---

# Trayscale v2.5.0 validation

This release hardens opt-in **Managed Exit Routing** with per-family IPv4/IPv6 conflict isolation, native Darwin `sysctl(NET_RT_DUMP2)` RIB observation, pre-delete reobservation, IOKit sleep/wake handling, read-only DNS advisories, mutual-exclusion Exit Node UI guards, and real-Mac `/private/var/run` (`0775 root:daemon`) runtime path handling.

## Local & live Mac verification (v2.5.0)

Verified on December 18, 2026, on arm64 macOS 27.2.1 (`26B131`) with Homebrew `tailscale` 1.106.5 / `tailscaled` 1.106.4 (`/var/run/tailscaled.socket`, `OperatorUser` configured, `CorpDNS: true`):

| Check | Result |
|---|---|
| `bash script/test.sh` | Passed shell syntax, 15 mocked app installer tests, 16 mocked helper installer tests, Swift core tests, expanded per-family/backoff/unusable-slot route policy tests, and the native helper self-test (binary `rt_msghdr2` RIB fixtures + live `sysctl(NET_RT_DUMP2)` + live `/var/run` parent traversal). |
| Build, signing, checksums | `bash install.sh --build-only` passed; `codesign --verify --strict` passed on `Trayscale.app` and `TrayscaleRouteHelper` (`2.5.0`); `shasum -a 256 -c SHA256SUMS` passed; zero Hangul syllables across all 23 tracked files. |
| Live helper install & startup | `sudo /bin/bash .../install_route_helper.sh` installed and started `local.trayscale.routing`. Live test initially caught `/private/var/run` (`0775 root:daemon`) rejection in `SecureFiles.trustedDirectory`; fixed with exact canonical `/private/var/run` `wheel`/`daemon` non-world-writable check and re-verified (`control.sock` `0600`, `helperVersion: 2.5.0`, `phase: ready`). |
| Live Exit Node activation | Selecting an Exit Node installed exactly `default <gw> UGS2cIg en0`, `0/1 US2cg utun0`, and `128.0/1 US2c utun0` alongside upstream `tailscaled`'s IPv6 `default link#15 UScg utun0` without triggering a false conflict. External IPv4 egress changed to the Exit Node's public IP; LAN gateway remained reachable; DNS resolution succeeded (`tailscaleDefaultResolverObserved: true`, `physicalIPv6Observed: false`, `phase: partial`). |
| Live Exit Node peer switch | Switching to a second online Exit Node updated external IPv4 egress cleanly with no route conflict or connectivity drop. |
| Live Exit Node clear (`#21395` recovery) | Running `tailscale set --exit-node=` cleared the Exit Node, removed all three `RTF_PROTO2` managed routes, preserved/restored `default <gw> UGScg en0`, returned helper status to `phase: ready`, and restored baseline external IPv4 egress. |
| Live disable | Sending `disable` transitioned cleanly to `phase: disabled` with zero leftover `RTF_PROTO2` routes and intact ordinary IPv4 connectivity. |

Remaining real-network scenarios still to test manually on applicable environments: dual-stack physical IPv6 underlay (link-local gateway `-ifscope`/`-ifp`), Wi-Fi/Ethernet interface handover, sleep/wake cycle, and explicit uninstall verification.

---

# Historical v2.4.0 validation

This release merges opt-in **Managed Exit Routing** (separate privileged route helper keeping the official Tailscale CLI and daemon unchanged) onto `main`.

## Local release verification

The release tree on `main` was verified on December 9, 2026, on arm64 macOS
with Apple Swift 6.4.2:

| Check | Local result |
|---|---|
| `bash script/test.sh` | Passed shell syntax, 15 mocked app installer tests, 16 mocked helper installer tests, Swift core and policy checks, and the native helper self-test. |
| Exit Node clear | Fixtures restored a missing physical default before either owned split and the scoped default. A foreign default survived cleanup. With repairs disabled, only owned routes were removed. |
| IPv6 | Fixtures covered link-local-only interfaces, a usable non-link-local address, IPv4-only and dual-stack Exit Node peers, and missing peer data. Switching to an IPv4-only peer withdrew managed IPv6 routes and preserved physical default repair. |
| Helper diagnostics and recovery | Fixtures parsed `link#` gateways with and without `G` and a `fe80::%utun1` gateway. Checks covered recovery flag expiry and early release, bounded single-line log text, and decoding status without a helper version. |
| Build and signing | `bash install.sh --build-only` passed. `codesign --verify --strict` passed separately for `dist/Trayscale.app` and `dist/Trayscale.app/Contents/Resources/TrayscaleRouteHelper`. `Info.plist` reported version `2.4.0`. The generated `dist/` directory was removed. |
| Repository audit | Zero Hangul syllables (U+AC00 through U+D7A3) across all 23 repository files. The C-locale-sorted SHA-256 manifest verified all 22 other files. |

## Earlier branch CI verification

Portable shell and mocked installer checks previously ran on Linux. Native checks passed in
[GitHub Actions run 47658947435](https://github.com/human30/trayscale/actions/runs/47658947435)
for implementation commit `b98a2eddaee8559e3ee132a7fbd9f2218218a519` on December 6,
2026. That runner used macOS 15.8.2 on arm64; app builds target macOS 13+ in Swift
5 language mode. The workflow did not install a LaunchDaemon, contact a live
daemon, or change real network routes.

| Branch check | Result |
|---|---|
| Shell syntax | Passed for the app installer, build wrapper, test runner, and helper install/uninstall scripts. |
| Portable installer tests | Passed after merging v2.3.0: 15 app installer tests and 16 privileged-helper installer/uninstaller tests. All system operations are mocked. |
| Swift core checks | Passed in macOS CI, including subprocess timeout/cancellation and daemon protocol fixtures. |
| Route policy and recovery fixtures | All checks passed in macOS CI, covering activation, current-interface handover, conflicts, missing default recovery, ownership, crashes, and uncertain subprocess outcomes. |
| Helper adapter self-test | Passed in macOS CI: protocol framing, IPv4/IPv6 route-table parsing, address normalization, and runtime socket-directory permissions. |
| Native app/helper build | Both binaries compiled and the app bundle was produced successfully in macOS CI. |
| Bundle integrity and resources | Both ad-hoc signatures verified; helper install/uninstall resources and Info.plist passed checks. |
| Source checksums | All 22 listed files passed in the implementation commit. |

Swift emitted sendability warnings for the menu app's existing subprocess/client
types captured by background closures. The Swift 5 build passed; this does not
claim complete Swift 6 strict-concurrency compatibility.

Live administrator installation, network handover, sleep/wake, exit-server
roaming, DERP fallback, external IPv4/IPv6 egress, and DNS behavior still need the
manual checks in [the routing guide](docs/managed-exit-routing.md). No live routing
or end-to-end privacy result is claimed by this branch's unit or build tests.

## Historical upstream v2.3.0 validation

The record below is preserved from the upstream release. It describes the
pre-helper version, not a new local macOS test of this branch.

Local verification ran on December 6, 2026, on an arm64 Mac running macOS 27.2.1 with Apple Swift 6.4.2.

| Check | Result |
|---|---|
| `bash script/test.sh` | Shell syntax passed for all three scripts. All 14 Python installer tests and all Swift core checks passed. |
| Exit Node advertising | Core tests decoded preferences with missing, empty, subnet-only, dual-stack, IPv4-only, and IPv6-only advertised routes. |
| Legacy installer warning | Mock installations succeeded with the legacy app only, LaunchAgent only, or both. Unrelated bundle and agent identifiers at the same paths produced no legacy warning. |
| Preference migration | An isolated in-memory fixture exercised the migration function with valid settings, existing destination values, invalid types and paths, a missing legacy domain, and a repeat launch. |
| Full app build | Optimized Swift 5 language-mode compilation linked Cocoa and UserNotifications for arm64 with a macOS 13 deployment target. The temporary executable was removed. Swift emitted concurrency warnings in existing background closures. |
| CI workflow | The workflow YAML parsed locally and its shell steps passed syntax checks. |
| Repository audit | Zero Hangul syllables in the U+AC00 through U+D7A3 range across all 14 repository files. |
| Checksums | `shasum -a 256 -c SHA256SUMS` verified all 13 files listed in the manifest, including the CI workflow and license. |

Live menu interaction, tailnet routing, and the GitHub-hosted CI run were outside this local verification.
