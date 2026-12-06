# Managed Exit Routing validation (unreleased)

This branch adds a separate privileged route helper while keeping the official
Tailscale CLI and daemon unchanged. It is based on upstream Trayscale v2.3.0
(`abbbc01a63c455799f98325097164555088afc0f`).

The development workspace is Linux and has no Swift compiler. Portable shell
and mocked installer checks can run here; Swift compilation, macOS API linking,
and the helper's nonprivileged fixture self-test are delegated to GitHub Actions.
The workflow does not install a LaunchDaemon or change real network routes.

| Branch check | Result |
|---|---|
| Shell syntax | Passed for the app installer, build wrapper, test runner, and helper install/uninstall scripts. |
| Portable installer tests | Passed after merging v2.3.0: 15 app installer tests and 16 privileged-helper installer/uninstaller tests. All system operations are mocked. |
| Route policy and recovery fixtures | Added scenarios for activation, current-interface handover, conflicts, missing default recovery, ownership, crashes, and uncertain subprocess outcomes. Execution awaits macOS CI. |
| Native app/helper build and fixture self-test | Awaiting macOS CI; not executable in this Linux workspace. |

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
