# Trayscale v2.4.0 validation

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
