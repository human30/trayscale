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
            [ "$#" -ge 2 ] || { printf 'Missing value for option: %s\n' "$1" >&2; exit 2; }
            FORWARD_ARGS+=("$1" "$2"); FORWARD_COUNT=$((FORWARD_COUNT + 2)); shift 2 ;;
        --help|-h)
            printf '%s\n' 'Usage: ./script/build_and_run.sh [--verify] [--logs] [--no-launch] [--tailscale ABS] [--socket ABS]'
            printf '%s\n' 'Builds and runs in project dist/ without modifying user login settings.'
            exit 0 ;;
        *) printf 'Unknown option: %s\n' "$1" >&2; exit 2 ;;
    esac
done
if [ "$NO_LAUNCH" -eq 1 ] && { [ "$VERIFY" -eq 1 ] || [ "$LOGS" -eq 1 ]; }; then
    printf '%s\n' '--no-launch cannot be combined with --verify or --logs.' >&2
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
                return 'Verified running: ' + expected;
            }
        }
        $.NSRunLoop.currentRunLoop.runUntilDate($.NSDate.dateWithTimeIntervalSinceNow(0.2));
    } while (Date.now() < deadline);
    throw new Error('Build succeeded, but the running app at the expected path could not be verified within 10 seconds.');
}
JXA
fi
if [ "$LOGS" -eq 1 ]; then
    printf '%s\n' 'Streaming app logs. Press Ctrl+C to stop.'
    /usr/bin/log stream --style compact --level info --predicate 'subsystem == "local.tailscaletray.app"'
fi
