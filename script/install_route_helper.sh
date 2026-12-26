#!/bin/bash
# Explicit administrator installation of Trayscale's optional routing helper.
# This script never installs, invokes, or restarts tailscale/tailscaled.
set -euo pipefail
umask 077

LABEL="local.trayscale.routing"
SERVICE="system/$LABEL"
HELPER_DIR="/Library/PrivilegedHelperTools"
HELPER_PATH="$HELPER_DIR/$LABEL"
DAEMON_DIR="/Library/LaunchDaemons"
DAEMON_PATH="$DAEMON_DIR/$LABEL.plist"
CONFIG_DIR="/Library/Application Support/TrayscaleRouting"
CONFIG_PATH="$CONFIG_DIR/config.json"
LOG_PATH="$CONFIG_DIR/helper.log"
LOCK_DIR="$CONFIG_DIR/install.lock"
APP_PATH=""
ALLOWED_UID=""
SOCKET_PATH=""
STAGE_DIR=""
TX_ACTIVE=0
WAS_LOADED=0
HAD_HELPER=0
HAD_DAEMON=0
HAD_CONFIG=0
PUBLISHED_HELPER=0
PUBLISHED_DAEMON=0
PUBLISHED_CONFIG=0
NEW_LOADED=0
PRESERVE_STAGE=0
LOCKED=0

say() { printf '%s\n' "$*"; }
fail() { printf 'Error: %s\n' "$*" >&2; exit 1; }
usage() {
    cat <<'USAGE'
Usage: sudo /bin/bash install_route_helper.sh --uid USER_ID [options]

  --uid NUMBER       Regular user's numeric UID permitted to control the helper
  --app /abs/path    App bundle to install from (default: this script's bundle)
  --socket /abs/path tailscaled socket (default: the app's TSSocketPath)
  --help             Print this help without making changes

Example, from an installed app (run id as your regular user):
  sudo /bin/bash "$HOME/Applications/Trayscale.app/Contents/Resources/install_route_helper.sh" --uid "$(id -u)"

Review the app and this installer before invoking sudo. The app uses local
ad-hoc signing; signature verification checks integrity, not publisher identity.
The helper runs as root, accepts only a fixed routing protocol from the selected
local UID, and never executes the Homebrew tailscale CLI. The upstream daemon
and its installation are unchanged. Existing valid matching config is retained.
To change the configured UID/socket, uninstall this helper first, then reinstall.
USAGE
}
need_value() { [ "$#" -ge 2 ] && [ -n "$2" ] || fail "Please provide a value after $1."; }
absolute_path() { case "$1" in /*) ;; *) fail "An absolute path is required: $1" ;; esac; }
while [ "$#" -gt 0 ]; do
    case "$1" in
        --uid) need_value "$@"; ALLOWED_UID="$2"; shift 2 ;;
        --app) need_value "$@"; APP_PATH="$2"; absolute_path "$2"; shift 2 ;;
        --socket) need_value "$@"; SOCKET_PATH="$2"; absolute_path "$2"; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) fail "Unknown option: $1 (see --help)" ;;
    esac
done

[ "$(/usr/bin/uname -s)" = Darwin ] || fail 'This helper installer requires macOS 13 or later.'
[ "$(/usr/bin/id -u)" -eq 0 ] || fail 'Run this explicit helper installer with sudo after reviewing it.'
MAC_VERSION="$(/usr/bin/sw_vers -productVersion)"
[ "${MAC_VERSION%%.*}" -ge 13 ] || fail 'macOS 13 or later is required.'
case "$ALLOWED_UID" in ''|0*|*[!0-9]*) fail '--uid must be a positive numeric regular-user UID.' ;; esac
[ "${#ALLOWED_UID}" -le 10 ] && [ "$ALLOWED_UID" -le 4294967294 ] || fail 'UID is outside the supported range.'
ALLOWED_NAME="$(/usr/bin/id -nu "$ALLOWED_UID" 2>/dev/null)" || fail 'The supplied UID does not identify a local user.'
[ "$(/usr/bin/id -u "$ALLOWED_NAME")" = "$ALLOWED_UID" ] || fail 'The supplied UID could not be resolved unambiguously.'

if [ -z "$APP_PATH" ]; then
    SCRIPT_DIR="$(cd "$(/usr/bin/dirname "${BASH_SOURCE[0]}")" && pwd -P)"
    APP_PATH="$(cd "$SCRIPT_DIR/../.." && pwd -P)"
fi
[ -d "$APP_PATH" ] && [ ! -L "$APP_PATH" ] || fail 'The app bundle must be an existing real directory.'
SOURCE_HELPER="$APP_PATH/Contents/Resources/TrayscaleRouteHelper"
SOURCE_INFO="$APP_PATH/Contents/Info.plist"
[ -f "$SOURCE_HELPER" ] && [ ! -L "$SOURCE_HELPER" ] && [ -x "$SOURCE_HELPER" ] || fail 'The app does not contain the routing helper executable.'
[ -f "$SOURCE_INFO" ] && [ ! -L "$SOURCE_INFO" ] || fail 'The app Info.plist is missing or is a symlink.'
[ "$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$SOURCE_INFO")" = local.trayscale.app ] || fail 'Unexpected app bundle identifier.'
/usr/bin/codesign --verify --strict "$APP_PATH" || fail 'The app bundle failed code signature verification.'
if [ -z "$SOCKET_PATH" ]; then
    SOCKET_PATH="$(/usr/bin/plutil -extract TSSocketPath raw -o - "$SOURCE_INFO")" || fail 'The app does not specify a tailscaled socket.'
fi
absolute_path "$SOCKET_PATH"

# Every privileged destination is fixed, root-owned, and non-writable by other
# users. Do not follow a symlink in a project-owned path or a system parent.
safe_directory() {
    [ -d "$1" ] && [ ! -L "$1" ] || fail "Expected a real directory: $1"
    local owner mode
    owner="$(/usr/bin/stat -f %u "$1")"
    mode="$(/usr/bin/stat -f %Lp "$1")"
    [ "$owner" -eq 0 ] && [ "$((8#$mode & 0022))" -eq 0 ] || fail "Directory must be root-owned and not group/world writable: $1"
}
safe_file() {
    [ -f "$1" ] && [ ! -L "$1" ] || fail "Expected a regular file without a symlink: $1"
    local owner mode links
    owner="$(/usr/bin/stat -f %u "$1")"
    mode="$(/usr/bin/stat -f %Lp "$1")"
    links="$(/usr/bin/stat -f %l "$1")"
    [ "$owner" -eq 0 ] && [ "$((8#$mode & 0022))" -eq 0 ] && [ "$links" -eq 1 ] || fail "File must be root-owned, not writable by others, and not hard-linked: $1"
}
safe_directory /Library
safe_directory '/Library/Application Support'
for directory in "$HELPER_DIR" "$DAEMON_DIR"; do
    if [ ! -e "$directory" ] && [ ! -L "$directory" ]; then /bin/mkdir -m 755 "$directory"; fi
    safe_directory "$directory"
done
if [ ! -e "$CONFIG_DIR" ] && [ ! -L "$CONFIG_DIR" ]; then /bin/mkdir -m 700 "$CONFIG_DIR"; fi
safe_directory "$CONFIG_DIR"
/usr/sbin/chown root:wheel "$CONFIG_DIR"
/bin/chmod 700 "$CONFIG_DIR"
if [ -e "$HELPER_PATH" ] || [ -L "$HELPER_PATH" ]; then safe_file "$HELPER_PATH"; HAD_HELPER=1; fi
if [ -e "$DAEMON_PATH" ] || [ -L "$DAEMON_PATH" ]; then
    safe_file "$DAEMON_PATH"
    [ "$(/usr/bin/plutil -extract Label raw -o - "$DAEMON_PATH")" = "$LABEL" ] || fail 'Refusing to replace a different LaunchDaemon.'
    [ "$(/usr/bin/plutil -extract ProgramArguments.0 raw -o - "$DAEMON_PATH")" = "$HELPER_PATH" ] || fail 'Existing LaunchDaemon points to an unexpected executable.'
    HAD_DAEMON=1
fi
if [ -e "$CONFIG_PATH" ] || [ -L "$CONFIG_PATH" ]; then
    safe_file "$CONFIG_PATH"
    [ "$(/usr/bin/stat -f %Lp "$CONFIG_PATH")" = 600 ] || fail 'Existing config must have mode 600. Inspect it before changing permissions.'
    HAD_CONFIG=1
fi
if [ -e "$LOG_PATH" ] || [ -L "$LOG_PATH" ]; then safe_file "$LOG_PATH"; fi

STAGE_DIR="$(/usr/bin/mktemp -d "$HELPER_DIR/.trayscale-routing.XXXXXX")"
/usr/sbin/chown root:wheel "$STAGE_DIR"
/bin/chmod 700 "$STAGE_DIR"

stop_job() {
    local pid attempt
    /bin/launchctl print "$SERVICE" >"$STAGE_DIR/job.txt" 2>/dev/null || return 0
    pid="$(/usr/bin/awk '$1 == "pid" && $2 == "=" { print $3; exit }' "$STAGE_DIR/job.txt")"
    case "$pid" in ''|*[!0-9]*) pid="" ;; esac
    /bin/launchctl bootout "$SERVICE" || return 1
    # bootout removes the job before SIGTERM; KeepAlive cannot restart it while
    # the helper removes only the routes in its own journal. Never send SIGKILL.
    if [ -n "$pid" ] && [ "$pid" -gt 1 ]; then
        for attempt in {1..15}; do
            /bin/kill -0 "$pid" 2>/dev/null || return 0
            /bin/sleep 1
        done
        # The process may have exited during the final sleep.
        /bin/kill -0 "$pid" 2>/dev/null || return 0
        printf 'Helper (PID %s) did not exit; inspect it before retrying.\n' "$pid" >&2
        return 1
    fi
}
cleanup() {
    local result=$?
    trap - EXIT INT TERM
    if [ "$result" -ne 0 ] && [ "$TX_ACTIVE" -eq 1 ]; then
        printf '%s\n' 'Helper installation failed; restoring the previous helper configuration.' >&2
        if [ "$NEW_LOADED" -eq 1 ] && ! stop_job; then
            PRESERVE_STAGE=1
            printf 'Could not stop the new helper. Recovery copies retained at: %s\n' "$STAGE_DIR" >&2
        else
            if [ "$PUBLISHED_HELPER" -eq 1 ]; then
                if [ "$HAD_HELPER" -eq 1 ]; then
                    /bin/mv -f "$STAGE_DIR/old-helper" "$HELPER_PATH" || PRESERVE_STAGE=1
                else
                    /bin/rm -f "$HELPER_PATH" || PRESERVE_STAGE=1
                fi
            fi
            if [ "$PUBLISHED_DAEMON" -eq 1 ]; then
                if [ "$HAD_DAEMON" -eq 1 ]; then
                    /bin/mv -f "$STAGE_DIR/old-daemon.plist" "$DAEMON_PATH" || PRESERVE_STAGE=1
                else
                    /bin/rm -f "$DAEMON_PATH" || PRESERVE_STAGE=1
                fi
            fi
            if [ "$PUBLISHED_CONFIG" -eq 1 ] && [ "$HAD_CONFIG" -eq 0 ]; then /bin/rm -f "$CONFIG_PATH" || PRESERVE_STAGE=1; fi
            if [ "$WAS_LOADED" -eq 1 ] && [ "$PRESERVE_STAGE" -eq 0 ]; then
                /bin/launchctl bootstrap system "$DAEMON_PATH" || printf '%s\n' 'Previous files restored, but the helper could not be restarted.' >&2
            fi
        fi
    fi
    if [ "$LOCKED" -eq 1 ]; then /bin/rmdir "$LOCK_DIR" || true; fi
    if [ "$PRESERVE_STAGE" -eq 1 ]; then printf 'Recovery copies retained at: %s\n' "$STAGE_DIR" >&2; fi
    if [ -n "$STAGE_DIR" ] && [ "$PRESERVE_STAGE" -eq 0 ]; then /bin/rm -rf "$STAGE_DIR"; fi
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
/bin/mkdir -m 700 "$LOCK_DIR" || fail 'Another helper install/uninstall is active, or a previous lock needs inspection.'
LOCKED=1

/bin/cp "$SOURCE_HELPER" "$STAGE_DIR/new-helper"
/usr/sbin/chown root:wheel "$STAGE_DIR/new-helper"
/bin/chmod 755 "$STAGE_DIR/new-helper"
# Verify the root-controlled copy, not only the user-writable source app.
/usr/bin/codesign --verify --strict "$STAGE_DIR/new-helper" || fail 'The staged helper failed code signature verification.'
if [ "$HAD_CONFIG" -eq 1 ]; then
    "$STAGE_DIR/new-helper" --check-config "$CONFIG_PATH" || fail 'The existing config is invalid; it has been preserved for inspection.'
    [ "$(/usr/bin/plutil -extract allowedUID raw -o - "$CONFIG_PATH")" = "$ALLOWED_UID" ] || fail 'Existing config selects a different UID. Uninstall before changing it.'
    [ "$(/usr/bin/plutil -extract tailscaleSocket raw -o - "$CONFIG_PATH")" = "$SOCKET_PATH" ] || fail 'Existing config selects a different socket. Uninstall before changing it.'
else
    /usr/bin/plutil -create xml1 "$STAGE_DIR/new-config.json"
    /usr/bin/plutil -insert version -integer 1 "$STAGE_DIR/new-config.json"
    /usr/bin/plutil -insert allowedUID -integer "$ALLOWED_UID" "$STAGE_DIR/new-config.json"
    /usr/bin/plutil -insert tailscaleSocket -string "$SOCKET_PATH" "$STAGE_DIR/new-config.json"
    /usr/bin/plutil -convert json "$STAGE_DIR/new-config.json"
    /usr/sbin/chown root:wheel "$STAGE_DIR/new-config.json"
    /bin/chmod 600 "$STAGE_DIR/new-config.json"
    "$STAGE_DIR/new-helper" --check-config "$STAGE_DIR/new-config.json" || fail 'The proposed config is invalid.'
fi

NEW_PLIST="$STAGE_DIR/new-daemon.plist"
/usr/bin/plutil -create xml1 "$NEW_PLIST"
/usr/bin/plutil -insert Label -string "$LABEL" "$NEW_PLIST"
/usr/bin/plutil -insert ProgramArguments -array "$NEW_PLIST"
/usr/bin/plutil -insert ProgramArguments.0 -string "$HELPER_PATH" "$NEW_PLIST"
/usr/bin/plutil -insert ProgramArguments.1 -string --config "$NEW_PLIST"
/usr/bin/plutil -insert ProgramArguments.2 -string "$CONFIG_PATH" "$NEW_PLIST"
/usr/bin/plutil -insert UserName -string root "$NEW_PLIST"
/usr/bin/plutil -insert GroupName -string wheel "$NEW_PLIST"
/usr/bin/plutil -insert RunAtLoad -bool true "$NEW_PLIST"
/usr/bin/plutil -insert KeepAlive -bool true "$NEW_PLIST"
/usr/bin/plutil -insert ThrottleInterval -integer 10 "$NEW_PLIST"
/usr/bin/plutil -insert ExitTimeOut -integer 10 "$NEW_PLIST"
/usr/bin/plutil -insert ProcessType -string Background "$NEW_PLIST"
/usr/bin/plutil -insert StandardOutPath -string "$LOG_PATH" "$NEW_PLIST"
/usr/bin/plutil -insert StandardErrorPath -string "$LOG_PATH" "$NEW_PLIST"
/usr/bin/plutil -lint "$NEW_PLIST" >/dev/null
/usr/sbin/chown root:wheel "$NEW_PLIST"
/bin/chmod 644 "$NEW_PLIST"
if [ "$HAD_HELPER" -eq 1 ]; then /bin/cp -p "$HELPER_PATH" "$STAGE_DIR/old-helper"; fi
if [ "$HAD_DAEMON" -eq 1 ]; then /bin/cp -p "$DAEMON_PATH" "$STAGE_DIR/old-daemon.plist"; fi
if /bin/launchctl print "$SERVICE" >/dev/null 2>&1; then
    [ "$HAD_HELPER" -eq 1 ] && [ "$HAD_DAEMON" -eq 1 ] && [ "$HAD_CONFIG" -eq 1 ] || fail 'A job with this label is loaded without the expected installed files. Inspect it manually.'
    WAS_LOADED=1
fi

# Everything that can be built and validated is ready before stopping the old
# service. Only our own job is stopped, and replacement paths are fixed.
# A successful bootout can leave the old process running briefly. Never
# bootstrap a second instance from rollback if shutdown was not confirmed.
stop_job || fail 'Failed to stop the old routing helper safely.'
TX_ACTIVE=1
PUBLISHED_HELPER=1
/bin/mv -f "$STAGE_DIR/new-helper" "$HELPER_PATH"
if [ "$HAD_CONFIG" -eq 0 ]; then
    PUBLISHED_CONFIG=1
    /bin/mv -f "$STAGE_DIR/new-config.json" "$CONFIG_PATH"
fi
PUBLISHED_DAEMON=1
/bin/mv -f "$NEW_PLIST" "$DAEMON_PATH"
/usr/bin/touch "$LOG_PATH"
/usr/sbin/chown root:wheel "$LOG_PATH"
/bin/chmod 600 "$LOG_PATH"
NEW_LOADED=1
/bin/launchctl bootstrap system "$DAEMON_PATH" || fail 'launchd could not start the routing helper.'
TX_ACTIVE=0
say "Installed optional routing helper for UID $ALLOWED_UID."
say 'Upstream tailscaled has not been modified or restarted.'
say 'Open Trayscale → Managed Exit Routing and explicitly enable managed routing.'
say "Helper log: $LOG_PATH"
say "To remove: sudo /bin/bash \"$APP_PATH/Contents/Resources/uninstall_route_helper.sh\""
