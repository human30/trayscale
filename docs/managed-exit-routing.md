# Managed Exit Routing

Managed Exit Routing is an **opt-in extension** introduced in Trayscale 2.4.0 for using another device as an Exit Node with open-source macOS `tailscaled`. Tailscale's [macOS comparison](https://tailscale.com/docs/concepts/macos-variants) documents that this client role is unsupported by the headless variant. Trayscale's separate helper supplies macOS route management for this use case; it does not turn that into an officially supported Tailscale configuration.

The upstream `tailscaled` binary remains stock. This feature does not patch, pin, replace, or restart it. Advertising this Mac as an Exit Node remains a separate daemon setting introduced in Trayscale 2.3.0.

## Install and enable

Use an already working, logged-in headless daemon and the regular user's operator access for changing Tailscale preferences. The routing helper additionally requires a root-owned daemon socket with trusted parent directories; `/var/run/tailscaled.socket` is the usual path.

### Option A: Homebrew (Recommended)

Install `trayscale` from `human30/tap`:

```bash
brew tap human30/tap
brew install trayscale
brew services start trayscale
```

Review and run the bundled helper installer in Terminal:

```bash
sudo /bin/bash "$(brew --prefix)/opt/trayscale/Trayscale.app/Contents/Resources/install_route_helper.sh" \
  --uid "$(id -u)" \
  --socket /var/run/tailscaled.socket
```

### Option B: Source install

Build from source as your regular user:

```bash
git clone https://github.com/human30/trayscale.git
cd trayscale
bash install.sh --socket /var/run/tailscaled.socket
```

The ordinary installer builds and ad-hoc signs both binaries, installs the menu app, and bundles the helper scripts. It performs no privileged service installation. Use `--tailscale /absolute/path/to/tailscale` if the standard Homebrew CLI paths do not apply.

Review and run the separate helper installer in Terminal:

```bash
sudo /bin/bash "$HOME/Applications/Trayscale.app/Contents/Resources/install_route_helper.sh" \
  --uid "$(id -u)" \
  --socket /var/run/tailscaled.socket
```

Run this command from your regular user's shell so `id -u` identifies that user. Adjust the app path if you installed elsewhere. **Routing Helper Setup…** can copy a command with the app's configured socket and your UID; the app does not execute sudo itself. Ad-hoc signature verification checks the bundle's integrity, not a publisher identity.

1. Open **Exit Node → Managed Exit Routing → Enable Managed Exit Routing**.
2. Wait for the helper to report that it is ready, then choose the desired peer in **Exit Node**.
3. Check **Managed Exit Routing** and **Routing Details…** for the separately observed IPv4 and IPv6 route state. A saved peer selection alone does not establish that traffic is using it.

The helper is an independent LaunchDaemon and continues after the menu app quits. Its enabled state persists. After updating the app, rerun `install_route_helper.sh` to update the service. **Routing Details…** shows the installed helper version and flags a mismatch with the app. Older helpers may show **Not reported**. Existing valid config is preserved when the UID and socket match.

### When an Exit Node does not respond

The online indicator can outlast a lost connection. On selection the app checks the current device identities, self-IP exclusion, preferences, and IPv4 default advertisement, then sends a Tailscale discovery ping with a three-second timeout (rejecting local-IP replies or canonical IP mismatches). Only after the peer responds does it request fresh helper route confirmation, then rechecks the device list, preferences, and helper freshness before saving the selection. If any check fails, the existing selection stays in place. Try again once the peer responds. A successful ping only establishes peer reachability. Use **Verify Egress IP** to check the external address.

## How routing is arranged

The menu app sends only bounded `status`, `enable`, `disable`, and `reconcile` requests. The root helper checks the connecting UID and independently reads daemon status/preferences, network interfaces, SystemConfiguration, and the kernel routing table. Requests cannot supply commands, executable paths, gateways, or route prefixes. The helper never executes the Homebrew CLI as root.

Before selection, the app requests reconciliation and waits for a newer observation. The helper checks for a usable physical IPv4 default and conflicts in both split routes and the scoped default without installing prospective routes. An IPv6 conflict alone does not prevent IPv4 selection. When routing is disabled and no cleanup or recovery remains, the helper skips daemon status queries and routing table scans.

The helper finds the current Tailscale `utun` by matching the daemon's own Tailscale IP addresses against active interfaces. It obtains each family's physical interface and router from the current SystemConfiguration global or primary-service state. It does not assume `utun0`, `en0`, or a gateway remembered from a previous network.

| Route class | Purpose |
|---|---|
| Interface-scoped physical IPv4 default | Keep an underlay route available for daemon transport sockets bound to the physical interface |
| `0.0.0.0/1` and `128.0.0.0/1` through the current Tailscale `utun` | Direct ordinary IPv4 traffic toward the selected Exit Node while allowing more-specific routes to retain priority |
| Physical IPv6 scoped default, then `::/1` and `8000::/1` through that `utun` | Apply the corresponding IPv6 arrangement only when a current usable physical IPv6 path is available |

When a dual-stack connection appears during an active Exit Node session, `tailscaled` may already have installed a direct IPv6 default on its own tunnel. The helper accepts that route as the unscoped default only if the live routing table shows a single usable, static `::/0` interface route with a matching link index on the current Tailscale tunnel and the selected peer advertises `::/0`. It never claims, deletes or replaces the tunnel default. The scoped physical IPv6 default must still be observed before either split can be added. A different tunnel, an IP gateway, a conflicting split or an ambiguous default still blocks IPv6 activation.

This design uses upstream [Darwin interface binding](https://github.com/tailscale/tailscale/blob/v1.106.3/net/netns/netns_darwin.go) and Apple's [interface-scoped routes](https://github.com/apple-oss-distributions/network_cmds/blob/main/route.tproj/route.8). It does not maintain exception lists of control-server, DERP, STUN, or peer endpoint IP addresses. The current implementation requires a usable physical IPv4 path; IPv6-only underlays are not enabled by this policy.

Reconciliation responds to Tailscale IPN events, SystemConfiguration changes, IOKit sleep/wake notifications, and filtered kernel routing notifications (ignoring high-frequency ARP/host-clone chatter while waking on non-host route, interface, and address updates). A 15-second fallback check covers missed events and daemon reconnection. The helper queries `tailscaled` directly over a native Unix-socket HTTP/1.1 client with post-connect `getpeereid` UID 0 verification (no root `curl` subprocesses), reads the kernel routing table directly via Darwin `sysctl(NET_RT_DUMP2)`, and evaluates conflicts and prerequisites independently per address family so IPv6 interference does not tear down active IPv4 Exit Node routing. Each change is followed by a fresh observation before the next planned route is applied. Existing conflicting or unusable (`RTF_BLACKHOLE` / `RTF_REJECT` / down) routes produce a status error instead of being borrowed or replaced.

### Ownership and recovery

One root-owned `state.json` journal records enabled state, routes added by the helper, an in-flight action, and a bounded recovery deadline. Journal updates write to a mode `0600` temporary file, `fsync` the file before atomic rename, and `fsync` the directory; config and journal reads use `O_NOFOLLOW` with `fstat` validation to avoid path-swap races. Managed routes carry the `RTF_PROTO2` marker. Cleanup requires the journal, marker, unique slot occupancy, and exact live route tuple to agree; the helper reobserves the RIB immediately before invoking `route delete`. Because XNU `route delete` matches destination, mask, and scope without an atomic gateway/marker compare-and-swap, a narrow residual TOCTOU window remains between pre-delete observation and deletion. A matching route that already existed is borrowed without being claimed; an externally replaced route or one that lost its marker is no longer treated as owned.

After a crash or uncertain command result, recovery compares the pending action with the next valid routing-table snapshot. An unavailable snapshot is not treated as an empty table. On Exit Node clearing, disable, `tailscale down`, network change, or shutdown, cleanup targets only proven-owned routes. During recovery the helper restores a missing unscoped physical default from **fresh SystemConfiguration state** before deleting owned `/1` routes and scoped defaults. It leaves a foreign default in place. Once cleanup settles after a clear, stop, or disable, the journal releases its recovery flag when all current defaults are present or the recovery window expires.

The helper ignores self-assigned link-local addresses while waiting for IPv4 configuration, and requires global unicast or ULA addresses for physical IPv6 (allowing link-local, ULA, or global unicast IPv6 routers while rejecting unspecified, loopback, multicast, and mapped addresses). Duplicate entries in a required route slot block activation even when their printed routes match. Before adding a physical default or tunnel split the helper verifies the live interface and gateway again; if the network or tunnel changed during the journal write, it clears the unexecuted intent and replans immediately without clobbering active IPv4 status or entering error backoff. If only IPv6 has returned, the existing recovery deadline stays in force while the helper waits for IPv4.

## Behavior and limits

- **Brief outages are accepted.** Exit changes, daemon restarts, `utun` renumbering, sleep/wake, and Wi-Fi/Ethernet changes can interrupt traffic while observations and routes converge.
- **Recovery is fail-open.** The policy prioritizes returning to an available physical connection. Traffic may leave directly during transitions or failure recovery. This is not a kill switch, and an unresolved cleanup failure can still interrupt connectivity. A failed daemon LocalAPI query (timeout or event race) holds the current managed routes for about 3 seconds, counted from when the failing query began, but only while every owned split route's `utun` is still up; retries inside that window are cut short at its end. If the tunnel is gone or the window ends, routes are withdrawn as above.
- **IPv6 is conditional.** The primary physical IPv6 interface needs a router and an active address outside the link-local range (`fe80::/10`). The router itself may be link-local. The helper also requires a single active Exit Node matching the selection, with `::/0` in its `AllowedIPs`. Missing or conflicting peer data leaves IPv6 unmanaged. Uncovered IPv6 can use the ordinary connection.
- **DNS is observed read-only, not enforced.** The helper inspects Tailscale's synthetic global DNS key in SystemConfiguration and daemon `CorpDNS` preference to surface an advisory warning when an Exit Node is active without an observed Tailscale global resolver. It does not modify DNS, test resolver paths, or prove an external IP change. Route status is a local observation, not an end-to-end privacy assertion.
- **Existing LAN routes remain.** More-specific LAN, host, and subnet routes retain priority. Managed mode does not implement native LAN blocking; the UI describes this as **Existing LAN Routes Preserved**. Outside managed mode, the LAN toggle only changes the daemon's preference.
- **The root boundary is narrow.** Config and journal are private root-owned files; local IPC accepts the configured UID or root. Unsafe paths, ambiguous routes, and unknown routing-table formats are rejected. The helper does not guarantee compatibility with every VPN, network topology, or future daemon change.

## Disable or uninstall

To stop managed routing, use **Disable Managed Exit Routing**. If there is no saved Exit Node, the app asks the helper to disable without sending a redundant clear command to the daemon.

Both **None** and **Disable Managed Exit Routing** check the current selection before clearing it. Trayscale requests a fresh observation from the helper, waits for active IPv4 routes, and reads the saved selection again. A change of peer, an unavailable helper, a conflict affecting IPv4 or an expired observation stops the clear. For an Exit Node chosen outside the app, enable **Managed Exit Routing**, wait for the IPv4 routes to be installed and choose **None** again. If the helper reports a conflict, check **Routing Details** before proceeding.

The checks only cover changes made through Trayscale. Clearing an Exit Node directly in the CLI can remove the ordinary default route while the helper is disabled. A direct CLI change can also race the final preferences check. Avoid changing the same selection from two clients at once.

Before uninstalling, choose **Exit Node → None**, wait for route recovery, then run (using your app bundle path, e.g. `$(brew --prefix)/opt/trayscale/Trayscale.app` or `$HOME/Applications/Trayscale.app`):

```bash
sudo /bin/bash "$(brew --prefix)/opt/trayscale/Trayscale.app/Contents/Resources/uninstall_route_helper.sh"
```

The uninstaller checks that a running daemon has no selected Exit Node, stops only the routing helper, waits for its graceful shutdown, and runs the final owned-route cleanup. It removes the helper binary, LaunchDaemon plist, and config only after cleanup succeeds. On failure it preserves the executable and recovery files for another attempt.

| Installed item | Path |
|---|---|
| Helper executable | `/Library/PrivilegedHelperTools/local.trayscale.routing` |
| LaunchDaemon | `/Library/LaunchDaemons/local.trayscale.routing.plist` |
| Config, journal, and log | `/Library/Application Support/TrayscaleRouting/` |
| Local control socket | `/var/run/trayscale-routing/control.sock` |

The root-owned journal and log remain after uninstall, with the saved enabled setting cleared so a later install starts disabled. No unrelated routes or directories are removed, and the upstream daemon is not restarted. When cleanup or preparation fails, check **Routing Details…** and `/Library/Application Support/TrayscaleRouting/helper.log`. The log records UTC timestamps, service lifecycle and cleanup results, status transitions, and bounded diagnostics from failed route commands. Idle checks with unchanged status are silent.

## Validation

`bash script/test.sh` exercises core behavior, pure route policy and crash-recovery scenarios, mocked installers, and a macOS helper self-test. CI additionally builds and verifies signed app/helper bundles and the checksum manifest. These checks do not install the root service, contact a live daemon, or change real routes. Consult [VALIDATION.md](../VALIDATION.md) for recorded execution results.

Real-network acceptance remains separate. Record macOS and Tailscale versions, interface names, helper status, and before/after routing tables (`netstat -rn -f inet` and `netstat -rn -f inet6`) for these cases:

| Scenario | What to verify on a real Mac |
|---|---|
| Enable, select, switch, clear, and disable | The observed routes follow the selected mode; ordinary connectivity returns after clearing |
| IPv4 and dual-stack connections | External IPv4/IPv6 egress matches the intended Exit Node; uncovered IPv6 is reported accurately |
| LAN access and DNS | Required LAN services remain reachable; independently check the resolver path and its suitability |
| Daemon restart and `utun` renumbering | New interface detection replaces only old owned routes |
| Official Tailscale update | The official daemon updates normally; compatible LocalAPI responses and current routes are rediscovered without a daemon patch |
| Exit-server endpoint change and direct/DERP transition | Transport reconnects through the current physical path without stale endpoint-IP exceptions; Exit Node egress is restored |
| Sleep/wake and Wi-Fi/Ethernet switching | Current physical gateways are used, with no stale-gateway restoration |
| Helper termination and restart | Journal recovery handles uncertain operations without claiming another program's routes |
| Existing VPN or conflicting routes | Conflicts are reported and foreign routes remain intact |
| Uninstall after clearing the Exit Node | Owned managed routes are removed, normal connectivity remains, and recovery files are retained |

A passing build or route fixture does not establish these real-network results. Recheck relevant cases after upstream Tailscale or macOS changes.

## References

- [Tailscale macOS variants and client limitations](https://tailscale.com/docs/concepts/macos-variants)
- [Tailscale Exit Nodes guide](https://tailscale.com/docs/features/exit-nodes)
- [Upstream Darwin transport interface binding, v1.106.3](https://github.com/tailscale/tailscale/blob/v1.106.3/net/netns/netns_darwin.go)
- [Client support request #1650](https://github.com/tailscale/tailscale/issues/1650) and [default-route issue #21395](https://github.com/tailscale/tailscale/issues/21395)
- [Apple SystemConfiguration dynamic store](https://developer.apple.com/documentation/systemconfiguration/scdynamicstore-gb2)
- [Apple route(8): interface scope and protocol flags](https://github.com/apple-oss-distributions/network_cmds/blob/main/route.tproj/route.8)
