#!/bin/bash
# Build and exercise only local fixtures; never contact a tailscaled daemon.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
TEST_DIR=""
trap '[ -z "$TEST_DIR" ] || rm -rf "$TEST_DIR"' EXIT
MODE="${1:-all}"
case "$MODE" in all|--portable) ;; *) printf '%s\n' '사용법: bash script/test.sh [--portable]' >&2; exit 2 ;; esac
bash -n "$ROOT_DIR/install.sh"
bash -n "$ROOT_DIR/script/build_and_run.sh"
bash -n "$ROOT_DIR/script/test.sh"
printf '%s\n' 'PASS: shell syntax'
if command -v python3 >/dev/null 2>&1; then
    python3 "$ROOT_DIR/tests/install_test.py"
else
    printf '%s\n' 'SKIP: Python 3가 없어 설치 흐름 모킹 테스트를 생략합니다.'
fi
[ "$MODE" != "--portable" ] || exit 0
TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/tailscaletray-tests.XXXXXX")"
if [ "$(uname -s)" = Darwin ]; then
    xcrun swiftc -swift-version 5 -parse-as-library \
        "$ROOT_DIR/TailscaleCore.swift" "$ROOT_DIR/tests/CoreTests.swift" -o "$TEST_DIR/CoreTests"
elif command -v swiftc >/dev/null 2>&1; then
    swiftc -swift-version 5 -parse-as-library \
        "$ROOT_DIR/TailscaleCore.swift" "$ROOT_DIR/tests/CoreTests.swift" -o "$TEST_DIR/CoreTests"
else
    printf '%s\n' 'Swift 컴파일러가 없어 코어 테스트를 실행할 수 없습니다. macOS에서 다시 실행해 주세요.' >&2
    exit 77
fi
"$TEST_DIR/CoreTests"
