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
        "$ROOT_DIR/Trayscale.swift" "$ROOT_DIR/TrayscaleCore.swift" \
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
