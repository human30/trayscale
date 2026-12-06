# Validation record — 2026-12-06 (v2.2.0)

## Executed on macOS (arm64, Apple Swift 6.4.2)

- `bash -n install.sh`, `script/build_and_run.sh`, `script/test.sh`: passed.
- `python3 tests/install_test.py`: 13 tests passed.
- `CoreTests.swift` (`bash script/test.sh`): all core checks passed.
- `xcrun swiftc` full app compilation (`Trayscale.swift` + `TrayscaleCore.swift`): passed.
- Korean character audit and legacy name audit across all tracked files: 0 occurrences.
- `shasum -a 256 -c SHA256SUMS`: passed.

## Homebrew Tap (`human30/tap`)

- Built and tested `human30/tap/trayscale` (`Trayscale.app`, bundle ID `local.trayscale.app`) via `brew upgrade` and `brew test`.
- Verified `codesign --verify --strict` on the installed `Trayscale.app` bundle.
- Verified background service startup via `brew services start trayscale`.
