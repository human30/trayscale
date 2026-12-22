#!/bin/bash
# Build locally; operate only on this app and its opt-in user LaunchAgent.
set -euo pipefail
umask 077

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
APP_NAME="Trayscale"
BUNDLE_ID="local.trayscale.app"
LEGACY_BUNDLE_ID="local.tailscaletray.app"
APP_PARENT="$HOME/Applications"
CLI_OVERRIDE=""
SOCKET_OVERRIDE=""
MODE="install"
DO_LAUNCH=1
LOGIN_MODE="preserve"
APP_DIR_SET=0
WORK_DIR=""
STAGE_DIR=""
BACKUP_DIR=""
AGENT_TEMP=""
TX_ACTIVE=0
OLD_APP_MOVED=0
NEW_APP_MOVED=0
AGENT_CHANGED=0
HAD_AGENT=0
RUNNING_BEFORE=0
APP_STOPPED=0
AGENT_BOOTED_OUT=0
APP_PATH=""
AGENT_PATH="$HOME/Library/LaunchAgents/$BUNDLE_ID.plist"

say() { printf '%s\n' "$*"; }
fail() { printf 'Error: %s\n' "$*" >&2; exit 1; }
usage() {
    cat <<'USAGE'
Usage: ./install.sh [options]

  --tailscale /abs/path   Open-source tailscale CLI binary path
  --socket /abs/path      Unix socket path for the matching tailscaled daemon
  --app-dir /abs/dir      Installation directory (default: ~/Applications)
  --no-launch             Do not launch the app after installing
  --login                 Enable auto-start at next macOS login
  --no-login              Remove this app's login LaunchAgent
  --local                 Build and run in project dist/ without changing login settings
  --build-only            Build app bundle in dist/ only (skips daemon check and launch)
  --help                  Show this help message

Requires macOS 13+ and Xcode Command Line Tools / Swift 5.7+.
Supports only an already running open-source/headless tailscaled daemon.
The official GUI / App Store Tailscale app is not supported.
Do not run with sudo. Does not install, restart, or alter permissions on tailscaled.
The optional routing helper is bundled but is never installed or started here.
Its separate administrator installer is in Trayscale.app/Contents/Resources.
Login auto-start is opt-in via --login; default installs preserve existing settings.
With --build-only, explicit or default paths are recorded even if absent on disk.
If an existing app in dist/ is running, --build-only aborts without replacing it.
USAGE
}
need_value() {
    [ "$#" -ge 2 ] && [ -n "$2" ] || fail "Please provide a value after $1."
}
absolute_path() { case "$1" in /*) ;; *) fail "Please provide an absolute path: $1" ;; esac; }
socket_fits() {
    # Darwin sockaddr_un.sun_path has 104 bytes, including the NUL terminator.
    local LC_ALL=C
    [ "${#1}" -lt 104 ]
}
while [ "$#" -gt 0 ]; do
    case "$1" in
        --tailscale) need_value "$@"; CLI_OVERRIDE="$2"; absolute_path "$2"; shift 2 ;;
        --socket) need_value "$@"; SOCKET_OVERRIDE="$2"; absolute_path "$2"
            socket_fits "$2" || fail "Socket path must be shorter than 104 bytes."; shift 2 ;;
        --app-dir) need_value "$@"; APP_PARENT="$2"; absolute_path "$2"; APP_DIR_SET=1; shift 2 ;;
        --no-launch) DO_LAUNCH=0; shift ;;
        --login) [ "$LOGIN_MODE" != "disable" ] || fail "--login and --no-login cannot be used together."; LOGIN_MODE="enable"; shift ;;
        --no-login) [ "$LOGIN_MODE" != "enable" ] || fail "--login and --no-login cannot be used together."; LOGIN_MODE="disable"; shift ;;
        --local) [ "$MODE" = "install" ] || fail "Choose only one build mode."; MODE="local"; shift ;;
        --build-only) [ "$MODE" = "install" ] || fail "Choose only one build mode."; MODE="build"; DO_LAUNCH=0; shift ;;
        --help|-h) usage; exit 0 ;;
        *) fail "Unknown option: $1 (see --help)" ;;
    esac
done
if [ "$MODE" != "install" ]; then
    [ "$LOGIN_MODE" = "preserve" ] || fail "Login options cannot be used with --local or --build-only."
    [ "$APP_DIR_SET" -eq 0 ] || fail "Output directory is fixed to project dist/ for --local and --build-only."
    APP_PARENT="$ROOT_DIR/dist"
fi

# All path-bearing values reach JXA as argv, never as generated source code.
running_app() {
    /usr/bin/osascript -l JavaScript - "$APP_PATH" "$BUNDLE_ID" "$1" <<'JXA'
ObjC.import('AppKit');
ObjC.import('Foundation');
function run(argv) {
    function canonical(path) {
        return ObjC.unwrap($(path).stringByStandardizingPath.stringByResolvingSymlinksInPath);
    }
    const expected = canonical(argv[0]);
    const apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier($(argv[1]));
    let matches = [];
    for (let i = 0; i < apps.count; i++) {
        const app = apps.objectAtIndex(i);
        if (app.bundleURL && canonical(ObjC.unwrap(app.bundleURL.path)) === expected) matches.push(app);
    }
    if (argv[2] === 'count') return matches.length;
    for (let i = 0; i < matches.length; i++) matches[i].terminate;
    const deadline = Date.now() + 10000;
    while (matches.some(function (app) { return !app.isTerminated; }) && Date.now() < deadline) {
        // NSRunningApplication caches changing properties until the main run
        // loop turns. Sleeping here would retain a stale isTerminated value.
        $.NSRunLoop.currentRunLoop.runUntilDate($.NSDate.dateWithTimeIntervalSinceNow(0.1));
    }
    if (matches.some(function (app) { return !app.isTerminated; })) {
        throw new Error('Running Trayscale did not quit. Please finish active transfers, quit from the menu bar, and try again.');
    }
    return matches.length;
}
JXA
}

cleanup() {
    local result=$?
    trap - EXIT INT TERM
    if [ "$result" -ne 0 ] && [ "$TX_ACTIVE" -eq 1 ]; then
        printf '%s\n' 'Installation failed; restoring previous app and login settings.' >&2
        if [ "$NEW_APP_MOVED" -eq 1 ] && [ -d "$APP_PATH" ]; then
            /bin/mv "$APP_PATH" "$STAGE_DIR/failed-new.app" || true
        fi
        if [ "$OLD_APP_MOVED" -eq 1 ] && [ -d "$BACKUP_DIR/Trayscale.app" ]; then
            if [ ! -e "$APP_PATH" ]; then
                /bin/mv "$BACKUP_DIR/Trayscale.app" "$APP_PATH" || true
            else
                printf 'Automatic restore failed. Previous app preserved at: %s\n' "$BACKUP_DIR/Trayscale.app" >&2
            fi
        fi
        if [ "$AGENT_CHANGED" -eq 1 ]; then
            if [ "$HAD_AGENT" -eq 1 ]; then
                /bin/cp -p "$BACKUP_DIR/login-agent.plist" "$AGENT_PATH" || true
            else
                /bin/rm -f "$AGENT_PATH" || true
            fi
        fi
        # A loaded login job is restored only on rollback. RunAtLoad can request
        # the previous app again; normal successful installs wait for next login.
        if [ "$AGENT_BOOTED_OUT" -eq 1 ] && [ "$HAD_AGENT" -eq 1 ] && [ -f "$AGENT_PATH" ] && [ -d "$APP_PATH" ]; then
            if /bin/launchctl bootstrap "gui/$TASK_UID" "$AGENT_PATH"; then
                printf '%s\n' 'Reloaded previous login job. The previous app may relaunch.' >&2
            else
                printf '%s\n' 'Restored login plist, but could not reload it into the current session. It will apply on next login.' >&2
            fi
        fi
        if [ "$APP_STOPPED" -eq 1 ] && [ "$RUNNING_BEFORE" -gt 0 ] && [ -d "$APP_PATH" ]; then
            /usr/bin/open -g "$APP_PATH" || true
        fi
    fi
    [ -z "$AGENT_TEMP" ] || /bin/rm -f "$AGENT_TEMP"
    [ -z "$WORK_DIR" ] || /bin/rm -rf "$WORK_DIR"
    [ -z "$STAGE_DIR" ] || /bin/rm -rf "$STAGE_DIR"
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

[ "$(/usr/bin/uname -s)" = "Darwin" ] || fail "This installer must be run on macOS 13 or later."
TASK_UID="$(/usr/bin/id -u)"
[ "$TASK_UID" -ne 0 ] || fail "Do not run with sudo/root. Run as the logged-in regular user."
MAC_VERSION="$(/usr/bin/sw_vers -productVersion)"
[ "${MAC_VERSION%%.*}" -ge 13 ] || fail "macOS 13 or later is required (current: $MAC_VERSION)."
SWIFT_VERSION="$(/usr/bin/xcrun swiftc --version 2>/dev/null)" || fail "Swift toolchain not found. Run xcode-select --install and try again."
if [[ "$SWIFT_VERSION" =~ ([0-9]+)\.([0-9]+) ]]; then
    SWIFT_MAJOR="${BASH_REMATCH[1]}"; SWIFT_MINOR="${BASH_REMATCH[2]}"
    [ "$SWIFT_MAJOR" -gt 5 ] || { [ "$SWIFT_MAJOR" -eq 5 ] && [ "$SWIFT_MINOR" -ge 7 ]; } || fail "Swift 5.7 or later is required."
else
    fail "Could not determine Swift version: $SWIFT_VERSION"
fi
TASK_ARCH="$(/usr/bin/uname -m)"
case "$TASK_ARCH" in arm64|x86_64) ;; *) fail "Unsupported Mac architecture: $TASK_ARCH" ;; esac
SDK_PATH="$(/usr/bin/xcrun --sdk macosx --show-sdk-path)" || fail "macOS SDK not found."
for source_file in Trayscale.swift TrayscaleCore.swift FileDrawer.swift RoutePolicy.swift RouteHelperProtocol.swift RouteHelperClient.swift TrayscaleRouteHelper.swift script/install_route_helper.sh script/uninstall_route_helper.sh; do
    [ -f "$ROOT_DIR/$source_file" ] || fail "Missing source file: $source_file"
done
WORK_DIR="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/trayscale-check.XXXXXX")"

CLI_PATH="$CLI_OVERRIDE"
if [ -z "$CLI_PATH" ]; then
    for candidate in /opt/homebrew/bin/tailscale /usr/local/bin/tailscale; do
        if [ -f "$candidate" ] && [ -x "$candidate" ]; then CLI_PATH="$candidate"; break; fi
    done
fi
if [ -z "$CLI_PATH" ]; then
    if [ "$MODE" = "build" ]; then
        if [ "$TASK_ARCH" = "arm64" ]; then CLI_PATH="/opt/homebrew/bin/tailscale"; else CLI_PATH="/usr/local/bin/tailscale"; fi
    else
        fail "Open-source tailscale CLI not found. Specify --tailscale /abs/path or use --build-only."
    fi
fi
# Resolve only to reject an official GUI app binary; retain the stable Homebrew
# symlink path in Info.plist so normal Homebrew upgrades keep working.
resolved_cli="$CLI_PATH"
link_count=0
while [ -L "$resolved_cli" ]; do
    link_count=$((link_count + 1))
    [ "$link_count" -le 40 ] || fail "CLI symlink loop detected."
    link_target="$(/usr/bin/readlink "$resolved_cli")"
    case "$link_target" in /*) resolved_cli="$link_target" ;; *) resolved_cli="$(dirname "$resolved_cli")/$link_target" ;; esac
done
case "$resolved_cli" in *.app/*) fail "Official GUI Tailscale app binary is not supported. Specify the open-source tailscale CLI and tailscaled Unix socket." ;; esac
if [ "$MODE" != "build" ] || [ -e "$CLI_PATH" ]; then
    [ -f "$CLI_PATH" ] && [ -x "$CLI_PATH" ] || fail "CLI must be an executable file: $CLI_PATH"
fi

SOCKET_PATH="$SOCKET_OVERRIDE"
if [ "$MODE" != "build" ]; then
    candidates=(/var/run/tailscaled.socket /opt/homebrew/var/run/tailscaled.socket /usr/local/var/run/tailscaled.socket)
    if [ -n "$SOCKET_OVERRIDE" ]; then candidates=("$SOCKET_OVERRIDE"); fi
    SOCKET_PATH=""
    for candidate in "${candidates[@]}"; do
        socket_fits "$candidate" || continue
        [ -S "$candidate" ] || continue
        if /usr/bin/curl --disable --silent --show-error --fail --noproxy '*' --connect-timeout 2 --max-time 5 \
            --unix-socket "$candidate" http://local-tailscaled.sock/localapi/v0/status \
            -o "$WORK_DIR/status.json" 2>"$WORK_DIR/probe-error.txt"; then
            if /usr/bin/plutil -extract BackendState raw -o /dev/null "$WORK_DIR/status.json" >/dev/null 2>&1; then
                SOCKET_PATH="$candidate"
                break
            fi
        fi
    done
    [ -n "$SOCKET_PATH" ] || fail "No accessible tailscaled Unix socket found. Verify the daemon is running and your user has LocalAPI read access, or pass --socket /abs/path (use --build-only for offline builds)."
    if ! /usr/bin/curl --disable --silent --show-error --fail --noproxy '*' --connect-timeout 2 --max-time 5 \
        --unix-socket "$SOCKET_PATH" 'http://local-tailscaled.sock/localapi/v0/files/?waitsec=0' \
        -o /dev/null 2>/dev/null; then
        say 'Note: LocalAPI file inbox check was denied. Taildrop and settings changes may require operator permissions for your user in tailscaled.'
    fi
else
    [ -n "$SOCKET_PATH" ] || SOCKET_PATH="/var/run/tailscaled.socket"
    say 'Build-only mode: skipping CLI and socket verification.'
fi
say "CLI: $CLI_PATH"
say "Socket: $SOCKET_PATH"

/bin/mkdir -p "$APP_PARENT"
APP_PARENT="$(cd "$APP_PARENT" && pwd -P)"
APP_PATH="$APP_PARENT/$APP_NAME.app"
if [ "$MODE" = "install" ]; then
    legacy_info="$APP_PARENT/TailscaleTray.app/Contents/Info.plist"
    legacy_agent="$HOME/Library/LaunchAgents/$LEGACY_BUNDLE_ID.plist"
    if { [ -f "$legacy_info" ] && [ "$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$legacy_info" 2>/dev/null)" = "$LEGACY_BUNDLE_ID" ]; } ||
       { [ -f "$legacy_agent" ] && [ "$(/usr/bin/plutil -extract Label raw -o - "$legacy_agent" 2>/dev/null)" = "$LEGACY_BUNDLE_ID" ]; }; then
        say "Warning: Quit legacy TailscaleTray from its menu bar icon and remove its app and LaunchAgent ($legacy_agent) so both apps do not compete for the same Taildrop inbox." >&2
    fi
fi
[ ! -L "$APP_PATH" ] || fail "Existing app path is a symlink. Specify a real installation directory: $APP_PATH"
if [ -e "$APP_PATH" ]; then
    existing_id="$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$APP_PATH/Contents/Info.plist" 2>/dev/null)" || fail "Could not read bundle identifier at existing path: $APP_PATH"
    [ "$existing_id" = "$BUNDLE_ID" ] || fail "Refusing to overwrite a different app: $APP_PATH ($existing_id)"
fi
if [ "$MODE" = "install" ] && [ -e "$AGENT_PATH" ]; then
    [ ! -L "$AGENT_PATH" ] || fail "Login LaunchAgent path is a symlink. Please inspect manually."
    agent_label="$(/usr/bin/plutil -extract Label raw -o - "$AGENT_PATH" 2>/dev/null)" || fail "Could not read existing login LaunchAgent."
    [ "$agent_label" = "$BUNDLE_ID" ] || fail "Refusing to overwrite a different LaunchAgent."
    HAD_AGENT=1
fi

# Build in the private temporary directory. Finder extensions can add
# resource forks to new directories under Documents before codesign runs.
STAGED_APP="$WORK_DIR/$APP_NAME.app"
CONTENTS="$STAGED_APP/Contents"
/bin/mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"
say "Building Swift binary ($TASK_ARCH, macOS 13+)..."
/usr/bin/xcrun swiftc -swift-version 5 -parse-as-library -O \
    -sdk "$SDK_PATH" -target "$TASK_ARCH-apple-macosx13.0" \
    -framework Cocoa -framework UserNotifications \
    "$ROOT_DIR/Trayscale.swift" "$ROOT_DIR/TrayscaleCore.swift" "$ROOT_DIR/FileDrawer.swift" \
    "$ROOT_DIR/RouteHelperProtocol.swift" "$ROOT_DIR/RouteHelperClient.swift" \
    -o "$CONTENTS/MacOS/$APP_NAME"

say 'Building optional routing helper (packaged only; no administrator changes)...'
/usr/bin/xcrun swiftc -swift-version 5 -parse-as-library -O \
    -sdk "$SDK_PATH" -target "$TASK_ARCH-apple-macosx13.0" \
    -framework SystemConfiguration -framework IOKit \
    "$ROOT_DIR/RoutePolicy.swift" "$ROOT_DIR/RouteHelperProtocol.swift" \
    "$ROOT_DIR/TrayscaleCore.swift" "$ROOT_DIR/TrayscaleRouteHelper.swift" \
    -o "$CONTENTS/Resources/TrayscaleRouteHelper"
/bin/cat "$ROOT_DIR/script/install_route_helper.sh" > "$CONTENTS/Resources/install_route_helper.sh"
/bin/cat "$ROOT_DIR/script/uninstall_route_helper.sh" > "$CONTENTS/Resources/uninstall_route_helper.sh"
/bin/chmod 755 "$CONTENTS/Resources" "$CONTENTS/Resources/TrayscaleRouteHelper" \
    "$CONTENTS/Resources/install_route_helper.sh" "$CONTENTS/Resources/uninstall_route_helper.sh"
/usr/bin/codesign --force --sign - "$CONTENTS/Resources/TrayscaleRouteHelper"
/usr/bin/codesign --verify --strict --verbose=1 "$CONTENTS/Resources/TrayscaleRouteHelper"

ICON_CREATED=0
if [ -f "$ROOT_DIR/script/generate_icon.swift" ] && [ -x /usr/bin/swift ] && [ -x /usr/bin/iconutil ]; then
    if /usr/bin/swift "$ROOT_DIR/script/generate_icon.swift" "$WORK_DIR/AppIcon.iconset" >/dev/null 2>&1 &&
       /usr/bin/iconutil -c icns "$WORK_DIR/AppIcon.iconset" -o "$CONTENTS/Resources/AppIcon.icns" >/dev/null 2>&1; then
        /bin/chmod 644 "$CONTENTS/Resources/AppIcon.icns"
        ICON_CREATED=1
    fi
fi

INFO_PLIST="$CONTENTS/Info.plist"
/usr/bin/plutil -create xml1 "$INFO_PLIST"
plist_string() { /usr/bin/plutil -insert "$1" -string "$2" "$INFO_PLIST"; }
plist_string CFBundleExecutable "$APP_NAME"
plist_string CFBundleIdentifier "$BUNDLE_ID"
plist_string CFBundleName "$APP_NAME"
plist_string CFBundleDisplayName "$APP_NAME"
plist_string CFBundlePackageType APPL
if [ "$ICON_CREATED" -eq 1 ]; then plist_string CFBundleIconFile AppIcon; fi
plist_string CFBundleShortVersionString 3.2.0
plist_string CFBundleVersion 3.2.0
plist_string LSMinimumSystemVersion 13.0
plist_string NSPrincipalClass NSApplication
plist_string NSDownloadsFolderUsageDescription 'Save files received via Taildrop to your Downloads folder.'
plist_string TSTailscaleBinary "$CLI_PATH"
plist_string TSSocketPath "$SOCKET_PATH"
/usr/bin/plutil -insert LSUIElement -bool true "$INFO_PLIST"
/usr/bin/plutil -lint "$INFO_PLIST" >/dev/null
/bin/chmod 755 "$STAGED_APP" "$CONTENTS" "$CONTENTS/MacOS" "$CONTENTS/MacOS/$APP_NAME"
/bin/chmod 644 "$INFO_PLIST"
/usr/bin/codesign --force --sign - "$STAGED_APP"
# Stage on the destination volume for an atomic final rename. Verify the
# actual staged copy, including when TMPDIR is on a different volume.
STAGE_DIR="$(/usr/bin/mktemp -d "$APP_PARENT/.trayscale-stage.XXXXXX")"
/bin/mv "$STAGED_APP" "$STAGE_DIR/$APP_NAME.app"
STAGED_APP="$STAGE_DIR/$APP_NAME.app"
/usr/bin/codesign --verify --strict --verbose=1 "$STAGED_APP"

WRITE_AGENT=0
if [ "$MODE" = "install" ] && { [ "$LOGIN_MODE" = "enable" ] || { [ "$LOGIN_MODE" = "preserve" ] && [ "$HAD_AGENT" -eq 1 ]; }; }; then
    WRITE_AGENT=1
    /bin/mkdir -p "$(dirname "$AGENT_PATH")"
    AGENT_TEMP="$(/usr/bin/mktemp "$(dirname "$AGENT_PATH")/.trayscale-login.XXXXXX")"
    /bin/rm -f "$AGENT_TEMP"
    /usr/bin/plutil -create xml1 "$AGENT_TEMP"
    /usr/bin/plutil -insert Label -string "$BUNDLE_ID" "$AGENT_TEMP"
    /usr/bin/plutil -insert ProgramArguments -array "$AGENT_TEMP"
    /usr/bin/plutil -insert ProgramArguments.0 -string /usr/bin/open "$AGENT_TEMP"
    /usr/bin/plutil -insert ProgramArguments.1 -string -g "$AGENT_TEMP"
    /usr/bin/plutil -insert ProgramArguments.2 -string "$APP_PATH" "$AGENT_TEMP"
    /usr/bin/plutil -insert RunAtLoad -bool true "$AGENT_TEMP"
    /usr/bin/plutil -insert KeepAlive -bool false "$AGENT_TEMP"
    /usr/bin/plutil -insert LimitLoadToSessionType -string Aqua "$AGENT_TEMP"
    /usr/bin/plutil -lint "$AGENT_TEMP" >/dev/null
    /bin/chmod 644 "$AGENT_TEMP"
fi

# No currently installed app has been stopped or changed above this point.
RUNNING_BEFORE="$(running_app count)" || fail "Could not check running app instances."
case "$RUNNING_BEFORE" in ''|*[!0-9]*) fail "Failed to parse running app count." ;; esac
if [ "$MODE" = "build" ] && [ "$RUNNING_BEFORE" -gt 0 ]; then
    fail "Existing app in dist/ is running; refusing to replace. Quit from the app menu and run --build-only again."
fi
if [ -e "$APP_PATH" ] || [ "$HAD_AGENT" -eq 1 ]; then
    BACKUP_DIR="$(/usr/bin/mktemp -d "$APP_PARENT/Trayscale.backup.$(/bin/date +%Y%m%d-%H%M%S).XXXXXX")"
fi
if [ "$HAD_AGENT" -eq 1 ]; then /bin/cp -p "$AGENT_PATH" "$BACKUP_DIR/login-agent.plist"; fi
TX_ACTIVE=1
if [ "$MODE" != "build" ] && [ "$RUNNING_BEFORE" -gt 0 ]; then
    running_app stop >/dev/null || fail "Failed to quit existing app. Installation aborted without modifying it."
    APP_STOPPED=1
fi
if [ "$MODE" = "install" ] && [ "$HAD_AGENT" -eq 1 ]; then
    if /bin/launchctl print "gui/$TASK_UID/$BUNDLE_ID" >/dev/null 2>&1; then
        /bin/launchctl bootout "gui/$TASK_UID/$BUNDLE_ID" || fail "Failed to unload existing login job. Installation aborted without modifying it."
        AGENT_BOOTED_OUT=1
    fi
fi
if [ -e "$APP_PATH" ]; then
    OLD_APP_MOVED=1
    /bin/mv "$APP_PATH" "$BACKUP_DIR/$APP_NAME.app"
fi
NEW_APP_MOVED=1
/bin/mv "$STAGED_APP" "$APP_PATH"
if [ "$WRITE_AGENT" -eq 1 ]; then
    AGENT_CHANGED=1
    /bin/mv "$AGENT_TEMP" "$AGENT_PATH"
    AGENT_TEMP=""
elif [ "$MODE" = "install" ] && [ "$LOGIN_MODE" = "disable" ] && [ "$HAD_AGENT" -eq 1 ]; then
    AGENT_CHANGED=1
    /bin/rm -f "$AGENT_PATH"
fi
if [ "$DO_LAUNCH" -eq 1 ]; then
    /usr/bin/open -g "$APP_PATH" || fail "Failed to launch the new bundle: $APP_PATH"
fi
TX_ACTIVE=0
say "Installed: $APP_PATH"
say "Optional routing helper setup: $APP_PATH/Contents/Resources/install_route_helper.sh (requires explicit administrator invocation)."
[ -z "$BACKUP_DIR" ] || say "Backup saved: $BACKUP_DIR"
if [ "$WRITE_AGENT" -eq 1 ]; then
    say 'Login auto-start enabled. It will apply on next macOS login.'
elif [ "$LOGIN_MODE" = "disable" ]; then
    say 'Login auto-start disabled for this app.'
fi
if [ "$DO_LAUNCH" -eq 1 ]; then
    say 'Launched app. Check the menu bar for connection status.'
fi
