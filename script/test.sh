#!/bin/bash
# Build and exercise only local fixtures; never contact a tailscaled daemon.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
TEST_DIR=""
trap '[ -z "$TEST_DIR" ] || rm -rf "$TEST_DIR"' EXIT
MODE="${1:-all}"
case "$MODE" in all|--portable) ;; *) printf '%s\n' 'Usage: bash script/test.sh [--portable]' >&2; exit 2 ;; esac
bash -n "$ROOT_DIR/install.sh"
bash -n "$ROOT_DIR/script/build_and_run.sh"
bash -n "$ROOT_DIR/script/build_dmg.sh"
bash -n "$ROOT_DIR/script/test.sh"
bash -n "$ROOT_DIR/script/install_route_helper.sh"
bash -n "$ROOT_DIR/script/uninstall_route_helper.sh"
printf '%s\n' 'PASS: shell syntax'
INSTALLER_VER="$(awk '$1 == "plist_string" && $2 == "CFBundleShortVersionString" { print $3; exit }' "$ROOT_DIR/install.sh")"
APP_FALLBACK_VER="$(sed -n 's/.*CFBundleShortVersionString.*?? "\([^"]*\)".*/\1/p' "$ROOT_DIR/Trayscale.swift" | head -n 1)"
HELPER_VER="$(sed -n 's/.*static let helperVersion = "\([^"]*\)".*/\1/p' "$ROOT_DIR/RouteHelperProtocol.swift" | head -n 1)"
if [ -z "$INSTALLER_VER" ] || [ "$INSTALLER_VER" != "$APP_FALLBACK_VER" ]; then
    printf 'FAIL: app version mismatch (install.sh=%s, app=%s)\n' "$INSTALLER_VER" "$APP_FALLBACK_VER" >&2
    exit 1
fi
if [ -z "$HELPER_VER" ] || ! grep -Fq 'RouteHelperStatus(helperVersion: RouteHelperLocation.helperVersion)' "$ROOT_DIR/TrayscaleRouteHelper.swift"; then
    printf 'FAIL: helper version must be defined in RouteHelperProtocol.swift and used by TrayscaleRouteHelper.swift (helper=%s)\n' "$HELPER_VER" >&2
    exit 1
fi
printf 'PASS: version consistency (app=%s, helper=%s)\n' "$INSTALLER_VER" "$HELPER_VER"
if command -v python3 >/dev/null 2>&1 && git -C "$ROOT_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    python3 - "$ROOT_DIR" <<'PY'
import subprocess, sys
root = sys.argv[1]
files = subprocess.check_output(["git", "-C", root, "ls-files"]).decode().splitlines()
for rel in files:
    if rel.endswith(".ko.md") or rel.endswith((".png", ".jpg", ".jpeg", ".webp", ".gif", ".icns")):
        continue
    text = open(f"{root}/{rel}", "rb").read().decode("utf-8", errors="replace")
    if rel == "README.md":
        text = text.replace("[\ud55c\uad6d\uc5b4](README.ko.md)", "")
    for ch in text:
        code = ord(ch)
        if 0xAC00 <= code <= 0xD7A3 or 0x1100 <= code <= 0x11FF or 0x3130 <= code <= 0x318F:
            print(f"FAIL: unexpected Hangul character in tracked file {rel}", file=sys.stderr)
            sys.exit(1)
print(f"PASS: zero unexpected Hangul across tracked files")
PY
fi
if command -v python3 >/dev/null 2>&1; then
    python3 "$ROOT_DIR/tests/install_test.py"
    python3 "$ROOT_DIR/tests/route_helper_install_test.py"
else
    printf '%s\n' 'SKIP: Python 3 is not available; skipping mocked installer tests.'
fi
[ "$MODE" != "--portable" ] || exit 0
TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/trayscale-tests.XXXXXX")"
if [ "$(uname -s)" = Darwin ]; then
    SWIFT_COMPILER=(xcrun swiftc)
elif command -v swiftc >/dev/null 2>&1; then
    SWIFT_COMPILER=(swiftc)
else
    printf '%s\n' 'Swift compiler not found; cannot run core tests. Run again on macOS.' >&2
    exit 77
fi
"${SWIFT_COMPILER[@]}" -swift-version 5 -parse-as-library \
    "$ROOT_DIR/TrayscaleCore.swift" "$ROOT_DIR/tests/CoreTests.swift" -o "$TEST_DIR/CoreTests"
"$TEST_DIR/CoreTests"
"${SWIFT_COMPILER[@]}" -swift-version 5 -parse-as-library \
    "$ROOT_DIR/RoutePolicy.swift" \
    "$ROOT_DIR/tests/RoutePolicyTests.swift" -o "$TEST_DIR/RoutePolicyTests"
"$TEST_DIR/RoutePolicyTests"
if [ "$(uname -s)" = Darwin ]; then
    "${SWIFT_COMPILER[@]}" -swift-version 5 -parse-as-library -D TRAYSCALE_MENU_TESTS \
        -framework Cocoa -framework UserNotifications \
        "$ROOT_DIR/Trayscale.swift" "$ROOT_DIR/TrayscaleCore.swift" "$ROOT_DIR/FileDrawer.swift" \
        "$ROOT_DIR/RouteHelperProtocol.swift" "$ROOT_DIR/RouteHelperClient.swift" \
        "$ROOT_DIR/tests/MenuTests.swift" -o "$TEST_DIR/MenuTests"
    "$TEST_DIR/MenuTests"
    "${SWIFT_COMPILER[@]}" -swift-version 5 -parse-as-library \
        -framework SystemConfiguration -framework IOKit \
        "$ROOT_DIR/RoutePolicy.swift" "$ROOT_DIR/RouteHelperProtocol.swift" \
        "$ROOT_DIR/TrayscaleCore.swift" "$ROOT_DIR/TrayscaleRouteHelper.swift" \
        -o "$TEST_DIR/TrayscaleRouteHelper"
    "$TEST_DIR/TrayscaleRouteHelper" --self-test
else
    printf '%s\n' 'SKIP: privileged helper binary self-test requires macOS; no system routes were changed.'
fi
