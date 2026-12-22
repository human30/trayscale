#!/bin/bash
# Explicit removal of only Trayscale's optional privileged routing helper.
set -euo pipefail
umask 077

LABEL="local.trayscale.routing"
SERVICE="system/$LABEL"
HELPER_PATH="/Library/PrivilegedHelperTools/$LABEL"
DAEMON_PATH="/Library/LaunchDaemons/$LABEL.plist"
CONFIG_DIR="/Library/Application Support/TrayscaleRouting"
CONFIG_PATH="$CONFIG_DIR/config.json"
LOCK_DIR="$CONFIG_DIR/install.lock"
LOCKED=0

say() { printf '%s\n' "$*"; }
fail() { printf 'Error: %s\n' "$*" >&2; exit 1; }
usage() {
    cat <<'USAGE'
Usage: sudo /bin/bash uninstall_route_helper.sh

Stops only local.trayscale.routing, waits for graceful route cleanup, and removes
its executable, LaunchDaemon plist, and config after cleanup succeeds. Disconnect
the Exit Node in Trayscale first. If cleanup cannot be verified, installed files
are preserved so you can retry. The root-owned state journal and log remain for
recovery; no directory is removed recursively. Upstream tailscaled is unchanged.
USAGE
}
case "${1:-}" in
    --help|-h) usage; exit 0 ;;
    '') [ "$#" -eq 0 ] || fail 'Unexpected empty argument.' ;;
    *) fail 'No options are accepted (see --help).' ;;
esac
[ "$(/usr/bin/uname -s)" = Darwin ] || fail 'This helper uninstaller requires macOS.'
[ "$(/usr/bin/id -u)" -eq 0 ] || fail 'Run this explicit helper uninstaller with sudo.'

safe_directory() {
    [ -d "$1" ] && [ ! -L "$1" ] || fail "Expected a real directory: $1"
    local owner mode
    owner="$(/usr/bin/stat -f %u "$1")"
    mode="$(/usr/bin/stat -f %Lp "$1")"
    [ "$owner" -eq 0 ] && [ "$((8#$mode & 0022))" -eq 0 ] || fail "Unsafe privileged directory: $1"
}
safe_file() {
    [ -f "$1" ] && [ ! -L "$1" ] || fail "Expected a regular file without a symlink: $1"
    local owner mode links
    owner="$(/usr/bin/stat -f %u "$1")"
    mode="$(/usr/bin/stat -f %Lp "$1")"
    links="$(/usr/bin/stat -f %l "$1")"
    [ "$owner" -eq 0 ] && [ "$((8#$mode & 0022))" -eq 0 ] && [ "$links" -eq 1 ] || fail "Unsafe privileged file: $1"
}
safe_directory /Library
safe_directory '/Library/Application Support'
if [ ! -e "$HELPER_PATH" ] && [ ! -L "$HELPER_PATH" ] && \
   [ ! -e "$DAEMON_PATH" ] && [ ! -L "$DAEMON_PATH" ] && \
   [ ! -e "$CONFIG_PATH" ] && [ ! -L "$CONFIG_PATH" ]; then
    if /bin/launchctl print "$SERVICE" >/dev/null 2>&1; then fail 'A helper job is loaded without its expected files. Inspect it manually.'; fi
    say 'The optional routing helper is not installed.'
    exit 0
fi
safe_directory /Library/PrivilegedHelperTools
safe_directory /Library/LaunchDaemons
safe_directory "$CONFIG_DIR"
safe_file "$HELPER_PATH"
safe_file "$DAEMON_PATH"
safe_file "$CONFIG_PATH"
[ "$(/usr/bin/stat -f %Lp "$CONFIG_PATH")" = 600 ] || fail 'Config must have mode 600.'
[ "$(/usr/bin/plutil -extract Label raw -o - "$DAEMON_PATH")" = "$LABEL" ] || fail 'Refusing to remove a different LaunchDaemon.'
[ "$(/usr/bin/plutil -extract ProgramArguments.0 raw -o - "$DAEMON_PATH")" = "$HELPER_PATH" ] || fail 'The LaunchDaemon points to an unexpected executable.'
/usr/bin/codesign --verify --strict "$HELPER_PATH" || fail 'The installed helper failed signature verification.'

cleanup() {
    local result=$?
    trap - EXIT INT TERM
    if [ "$LOCKED" -eq 1 ]; then
        /bin/rm -f "$LOCK_DIR/job.txt" "$LOCK_DIR/state.json"
        /bin/rmdir "$LOCK_DIR" || true
    fi
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
/bin/mkdir -m 700 "$LOCK_DIR" || fail 'Another helper install/uninstall is active, or a previous lock needs inspection.'
LOCKED=1

# Reject removal while an Exit Node is selected: the helper is what maintains
# that mode's routes for the unmodified headless macOS daemon.
"$HELPER_PATH" --check-uninstall --config "$CONFIG_PATH" || fail 'Uninstall preflight failed. Disconnect the Exit Node and retry; existing files are preserved.'
if /bin/launchctl print "$SERVICE" >"$LOCK_DIR/job.txt" 2>/dev/null; then
    HELPER_PID="$(/usr/bin/awk '$1 == "pid" && $2 == "=" { print $3; exit }' "$LOCK_DIR/job.txt")"
    case "$HELPER_PID" in ''|*[!0-9]*) HELPER_PID="" ;; esac
    /bin/launchctl bootout "$SERVICE" || fail 'Could not stop the routing helper; files are preserved.'
    if [ -n "$HELPER_PID" ] && [ "$HELPER_PID" -gt 1 ]; then
        for attempt in {1..15}; do
            /bin/kill -0 "$HELPER_PID" 2>/dev/null || break
            /bin/sleep 1
        done
        if /bin/kill -0 "$HELPER_PID" 2>/dev/null; then fail 'The helper has not exited. Files and journal are preserved for recovery.'; fi
    fi
fi
"$HELPER_PATH" --cleanup-only --config "$CONFIG_PATH" || fail 'Some routes could not be safely cleaned up. The stopped helper and its recovery journal are preserved; retry after inspecting the helper log.'
# A later install must start disabled, so clear only the saved opt-in. Edit a
# copy and rename it so an interrupted run cannot damage the recovery journal.
STATE_PATH="$CONFIG_DIR/state.json"
if [ -e "$STATE_PATH" ] || [ -L "$STATE_PATH" ]; then
    safe_file "$STATE_PATH"
    if [ "$(/usr/bin/plutil -extract enabled raw -o - "$STATE_PATH" 2>/dev/null)" = true ]; then
        STATE_COPY="$LOCK_DIR/state.json"
        if ! /bin/cp -p "$STATE_PATH" "$STATE_COPY" ||
           ! /usr/bin/plutil -replace enabled -bool false "$STATE_COPY" ||
           ! /bin/chmod 600 "$STATE_COPY" || ! /bin/mv -f "$STATE_COPY" "$STATE_PATH"; then
            fail 'Could not reset the saved routing setting; files are preserved. Retry the uninstall.'
        fi
    fi
fi
/bin/rm -f "$DAEMON_PATH" "$HELPER_PATH" "$CONFIG_PATH"
say 'Removed the optional routing helper and its LaunchDaemon.'
say "Preserved root-owned recovery journal and log in: $CONFIG_DIR"
say 'Upstream tailscaled has not been modified or restarted.'
