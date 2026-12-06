# Trayscale v2.3.0 validation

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
