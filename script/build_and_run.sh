#!/bin/bash
# One compiler/build path: delegate all packaging to install.sh.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
VERIFY=0
LOGS=0
NO_LAUNCH=0
FORWARD_ARGS=()
FORWARD_COUNT=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --verify) VERIFY=1; shift ;;
        --logs) LOGS=1; shift ;;
        --no-launch) NO_LAUNCH=1; FORWARD_ARGS+=("$1"); FORWARD_COUNT=$((FORWARD_COUNT + 1)); shift ;;
        --tailscale|--socket)
            [ "$#" -ge 2 ] || { printf '값이 필요합니다: %s\n' "$1" >&2; exit 2; }
            FORWARD_ARGS+=("$1" "$2"); FORWARD_COUNT=$((FORWARD_COUNT + 2)); shift 2 ;;
        --help|-h)
            printf '%s\n' '사용법: ./script/build_and_run.sh [--verify] [--logs] [--no-launch] [--tailscale ABS] [--socket ABS]'
            printf '%s\n' '프로젝트 dist에 빌드·실행합니다. 사용자 로그인 설정을 변경하지 않습니다.'
            exit 0 ;;
        *) printf '알 수 없는 옵션: %s\n' "$1" >&2; exit 2 ;;
    esac
done
if [ "$NO_LAUNCH" -eq 1 ] && { [ "$VERIFY" -eq 1 ] || [ "$LOGS" -eq 1 ]; }; then
    printf '%s\n' '--no-launch와 --verify/--logs는 함께 사용할 수 없습니다.' >&2
    exit 2
fi
# Bash 3.2 with nounset rejects expansion of an empty array.
if [ "$FORWARD_COUNT" -gt 0 ]; then
    "$ROOT_DIR/install.sh" --local "${FORWARD_ARGS[@]}"
else
    "$ROOT_DIR/install.sh" --local
fi
if [ "$VERIFY" -eq 1 ]; then
    /usr/bin/osascript -l JavaScript - "$ROOT_DIR/dist/TailscaleTray.app" <<'JXA'
ObjC.import('AppKit');
ObjC.import('Foundation');
function run(argv) {
    const expected = ObjC.unwrap($(argv[0]).stringByStandardizingPath.stringByResolvingSymlinksInPath);
    const deadline = Date.now() + 10000;
    do {
        const apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier('local.tailscaletray.app');
        for (let i = 0; i < apps.count; i++) {
            const app = apps.objectAtIndex(i);
            if (app.bundleURL && ObjC.unwrap(app.bundleURL.path.stringByStandardizingPath.stringByResolvingSymlinksInPath) === expected) {
                return '실행 확인: ' + expected;
            }
        }
        $.NSRunLoop.currentRunLoop.runUntilDate($.NSDate.dateWithTimeIntervalSinceNow(0.2));
    } while (Date.now() < deadline);
    throw new Error('빌드는 완료됐지만 10초 안에 해당 경로의 앱 실행을 확인하지 못했습니다.');
}
JXA
fi
if [ "$LOGS" -eq 1 ]; then
    printf '%s\n' '앱 로그를 표시합니다. 종료하려면 Ctrl+C를 누르세요.'
    /usr/bin/log stream --style compact --level info --predicate 'subsystem == "local.tailscaletray.app"'
fi
