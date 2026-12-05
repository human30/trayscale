#!/bin/bash
# Build locally; operate only on this app and its opt-in user LaunchAgent.
set -euo pipefail
umask 077

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
APP_NAME="TailscaleTray"
BUNDLE_ID="local.tailscaletray.app"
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
fail() { printf '오류: %s\n' "$*" >&2; exit 1; }
usage() {
    cat <<'USAGE'
사용법: ./install.sh [옵션]

  --tailscale /절대/경로   사용할 오픈소스 tailscale CLI
  --socket /절대/경로     같은 tailscaled의 Unix 소켓
  --app-dir /절대/폴더    설치 폴더 (기본: ~/Applications)
  --no-launch            설치 후 실행하지 않음
  --login                다음 macOS 로그인부터 자동 실행
  --no-login             이 앱의 자동 실행 LaunchAgent 제거
  --local                프로젝트 dist에 설치·실행, 로그인 설정 건드리지 않음
  --build-only           dist에 앱만 빌드 (데몬 검사·설치·실행 없음)
  --help                 도움말

macOS 13+, Xcode Command Line Tools/Swift 5.7+가 필요합니다.
이미 실행 중인 오픈소스/headless tailscaled만 지원합니다.
공식 GUI/App Store Tailscale 앱은 이 보조 앱의 지원 대상이 아닙니다.
sudo로 실행하지 마세요. tailscaled의 설치·재시작·권한 변경은 하지 않습니다.
자동 실행은 --login으로 선택하며 기본 설치는 기존 설정을 유지합니다.
--build-only에서는 경로가 없어도 명시한 경로/기본 경로를 번들에 기록합니다.
dist의 기존 앱이 실행 중이면 --build-only는 교체하지 않고 중단합니다.
USAGE
}
need_value() {
    [ "$#" -ge 2 ] && [ -n "$2" ] || fail "$1 뒤에 값을 지정해 주세요."
}
absolute_path() { case "$1" in /*) ;; *) fail "절대 경로를 사용해 주세요: $1" ;; esac; }
while [ "$#" -gt 0 ]; do
    case "$1" in
        --tailscale) need_value "$@"; CLI_OVERRIDE="$2"; absolute_path "$2"; shift 2 ;;
        --socket) need_value "$@"; SOCKET_OVERRIDE="$2"; absolute_path "$2"; shift 2 ;;
        --app-dir) need_value "$@"; APP_PARENT="$2"; absolute_path "$2"; APP_DIR_SET=1; shift 2 ;;
        --no-launch) DO_LAUNCH=0; shift ;;
        --login) [ "$LOGIN_MODE" != "disable" ] || fail "--login과 --no-login은 함께 쓸 수 없습니다."; LOGIN_MODE="enable"; shift ;;
        --no-login) [ "$LOGIN_MODE" != "enable" ] || fail "--login과 --no-login은 함께 쓸 수 없습니다."; LOGIN_MODE="disable"; shift ;;
        --local) [ "$MODE" = "install" ] || fail "빌드 모드는 하나만 선택해 주세요."; MODE="local"; shift ;;
        --build-only) [ "$MODE" = "install" ] || fail "빌드 모드는 하나만 선택해 주세요."; MODE="build"; DO_LAUNCH=0; shift ;;
        --help|-h) usage; exit 0 ;;
        *) fail "알 수 없는 옵션: $1 (--help 참고)" ;;
    esac
done
if [ "$MODE" != "install" ]; then
    [ "$LOGIN_MODE" = "preserve" ] || fail "--local/--build-only에서는 로그인 옵션을 사용할 수 없습니다."
    [ "$APP_DIR_SET" -eq 0 ] || fail "--local/--build-only의 출력은 프로젝트 dist로 고정됩니다."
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
        throw new Error('실행 중인 TailscaleTray가 종료되지 않았습니다. 전송을 마친 뒤 앱 메뉴에서 종료하고 다시 실행해 주세요.');
    }
    return matches.length;
}
JXA
}

cleanup() {
    local result=$?
    trap - EXIT INT TERM
    if [ "$result" -ne 0 ] && [ "$TX_ACTIVE" -eq 1 ]; then
        printf '%s\n' '설치가 완료되지 않아 이전 앱/로그인 설정을 복원합니다.' >&2
        if [ "$NEW_APP_MOVED" -eq 1 ] && [ -d "$APP_PATH" ]; then
            /bin/mv "$APP_PATH" "$STAGE_DIR/failed-new.app" || true
        fi
        if [ "$OLD_APP_MOVED" -eq 1 ] && [ -d "$BACKUP_DIR/TailscaleTray.app" ]; then
            if [ ! -e "$APP_PATH" ]; then
                /bin/mv "$BACKUP_DIR/TailscaleTray.app" "$APP_PATH" || true
            else
                printf '자동 복원에 실패했습니다. 이전 앱을 보존했습니다: %s\n' "$BACKUP_DIR/TailscaleTray.app" >&2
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
                printf '%s\n' '이전 로그인 작업을 다시 등록했습니다. 기존 앱이 다시 실행될 수 있습니다.' >&2
            else
                printf '%s\n' '이전 로그인 파일은 복원했지만 현재 세션에 재등록하지 못했습니다. 다음 로그인 때 다시 적용됩니다.' >&2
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

[ "$(/usr/bin/uname -s)" = "Darwin" ] || fail "이 설치 프로그램은 macOS 13 이상에서 실행해야 합니다."
TASK_UID="$(/usr/bin/id -u)"
[ "$TASK_UID" -ne 0 ] || fail "sudo/root로 실행하지 마세요. 로그인한 일반 사용자로 실행해 주세요."
MAC_VERSION="$(/usr/bin/sw_vers -productVersion)"
[ "${MAC_VERSION%%.*}" -ge 13 ] || fail "macOS 13 이상이 필요합니다 (현재 $MAC_VERSION)."
SWIFT_VERSION="$(/usr/bin/xcrun swiftc --version 2>/dev/null)" || fail "Swift 도구를 찾지 못했습니다. xcode-select --install 후 다시 실행해 주세요."
if [[ "$SWIFT_VERSION" =~ ([0-9]+)\.([0-9]+) ]]; then
    SWIFT_MAJOR="${BASH_REMATCH[1]}"; SWIFT_MINOR="${BASH_REMATCH[2]}"
    [ "$SWIFT_MAJOR" -gt 5 ] || { [ "$SWIFT_MAJOR" -eq 5 ] && [ "$SWIFT_MINOR" -ge 7 ]; } || fail "Swift 5.7 이상이 필요합니다."
else
    fail "Swift 버전을 확인할 수 없습니다: $SWIFT_VERSION"
fi
TASK_ARCH="$(/usr/bin/uname -m)"
case "$TASK_ARCH" in arm64|x86_64) ;; *) fail "지원하지 않는 Mac 아키텍처입니다: $TASK_ARCH" ;; esac
SDK_PATH="$(/usr/bin/xcrun --sdk macosx --show-sdk-path)" || fail "macOS SDK를 찾지 못했습니다."
for source_file in TailscaleTray.swift TailscaleCore.swift; do
    [ -f "$ROOT_DIR/$source_file" ] || fail "소스 파일이 없습니다: $source_file"
done
WORK_DIR="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/tailscaletray-check.XXXXXX")"

CLI_PATH="$CLI_OVERRIDE"
if [ -z "$CLI_PATH" ]; then
    for candidate in /opt/homebrew/bin/tailscale /usr/local/bin/tailscale; do
        if [ -x "$candidate" ]; then CLI_PATH="$candidate"; break; fi
    done
fi
if [ -z "$CLI_PATH" ]; then
    if [ "$MODE" = "build" ]; then
        if [ "$TASK_ARCH" = "arm64" ]; then CLI_PATH="/opt/homebrew/bin/tailscale"; else CLI_PATH="/usr/local/bin/tailscale"; fi
    else
        fail "오픈소스 tailscale CLI를 찾지 못했습니다. --tailscale /절대/경로를 지정하거나 --build-only로 앱만 빌드해 주세요."
    fi
fi
# Resolve only to reject an official GUI app binary; retain the stable Homebrew
# symlink path in Info.plist so normal Homebrew upgrades keep working.
resolved_cli="$CLI_PATH"
link_count=0
while [ -L "$resolved_cli" ]; do
    link_count=$((link_count + 1))
    [ "$link_count" -le 40 ] || fail "CLI 심볼릭 링크가 순환합니다."
    link_target="$(/usr/bin/readlink "$resolved_cli")"
    case "$link_target" in /*) resolved_cli="$link_target" ;; *) resolved_cli="$(dirname "$resolved_cli")/$link_target" ;; esac
done
case "$resolved_cli" in *.app/*) fail "공식 GUI 앱의 실행 파일은 지원하지 않습니다. 오픈소스 tailscale CLI와 tailscaled Unix 소켓을 지정해 주세요." ;; esac
if [ "$MODE" != "build" ]; then
    [ -x "$CLI_PATH" ] || fail "실행 가능한 CLI가 아닙니다: $CLI_PATH"
fi

SOCKET_PATH="$SOCKET_OVERRIDE"
if [ "$MODE" != "build" ]; then
    candidates=(/var/run/tailscaled.socket /opt/homebrew/var/run/tailscaled.socket /usr/local/var/run/tailscaled.socket)
    if [ -n "$SOCKET_OVERRIDE" ]; then candidates=("$SOCKET_OVERRIDE"); fi
    SOCKET_PATH=""
    for candidate in "${candidates[@]}"; do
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
    [ -n "$SOCKET_PATH" ] || fail "접근 가능한 tailscaled Unix 소켓을 찾지 못했습니다. 데몬이 이미 실행 중인지와 현재 사용자의 LocalAPI 읽기 권한을 확인한 뒤 --socket /절대/경로를 지정해 주세요. 오프라인 빌드는 --build-only를 사용하세요."
    if ! /usr/bin/curl --disable --silent --show-error --fail --noproxy '*' --connect-timeout 2 --max-time 5 \
        --unix-socket "$SOCKET_PATH" 'http://local-tailscaled.sock/localapi/v0/files/?waitsec=0' \
        -o /dev/null 2>/dev/null; then
        say '참고: LocalAPI 파일 수신 조회가 허용되지 않았습니다. Taildrop/설정 변경에는 데몬에서 현재 사용자에게 부여한 관리 권한이 필요할 수 있습니다.'
    fi
else
    [ -n "$SOCKET_PATH" ] || SOCKET_PATH="/var/run/tailscaled.socket"
    say '앱만 빌드합니다. CLI/소켓 연결은 검증하지 않았습니다.'
fi
say "CLI: $CLI_PATH"
say "소켓: $SOCKET_PATH"

/bin/mkdir -p "$APP_PARENT"
APP_PARENT="$(cd "$APP_PARENT" && pwd -P)"
APP_PATH="$APP_PARENT/$APP_NAME.app"
[ ! -L "$APP_PATH" ] || fail "기존 앱 경로가 심볼릭 링크입니다. 실제 설치 폴더를 지정해 주세요: $APP_PATH"
if [ -e "$APP_PATH" ]; then
    existing_id="$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$APP_PATH/Contents/Info.plist" 2>/dev/null)" || fail "기존 경로의 앱 식별자를 확인할 수 없습니다: $APP_PATH"
    [ "$existing_id" = "$BUNDLE_ID" ] || fail "다른 앱을 덮어쓰지 않습니다: $APP_PATH ($existing_id)"
fi
if [ "$MODE" = "install" ] && [ -e "$AGENT_PATH" ]; then
    [ ! -L "$AGENT_PATH" ] || fail "로그인 LaunchAgent 경로가 심볼릭 링크입니다. 수동으로 확인해 주세요."
    agent_label="$(/usr/bin/plutil -extract Label raw -o - "$AGENT_PATH" 2>/dev/null)" || fail "기존 로그인 LaunchAgent를 읽을 수 없습니다."
    [ "$agent_label" = "$BUNDLE_ID" ] || fail "다른 LaunchAgent를 덮어쓰지 않습니다."
    HAD_AGENT=1
fi

STAGE_DIR="$(/usr/bin/mktemp -d "$APP_PARENT/.tailscaletray-stage.XXXXXX")"
STAGED_APP="$STAGE_DIR/$APP_NAME.app"
CONTENTS="$STAGED_APP/Contents"
/bin/mkdir -p "$CONTENTS/MacOS"
say "Swift 빌드 중 ($TASK_ARCH, macOS 13+)..."
/usr/bin/xcrun swiftc -swift-version 5 -parse-as-library -O \
    -sdk "$SDK_PATH" -target "$TASK_ARCH-apple-macosx13.0" \
    -framework Cocoa -framework UserNotifications \
    "$ROOT_DIR/TailscaleTray.swift" "$ROOT_DIR/TailscaleCore.swift" \
    -o "$CONTENTS/MacOS/$APP_NAME"

INFO_PLIST="$CONTENTS/Info.plist"
/usr/bin/plutil -create xml1 "$INFO_PLIST"
plist_string() { /usr/bin/plutil -insert "$1" -string "$2" "$INFO_PLIST"; }
plist_string CFBundleExecutable "$APP_NAME"
plist_string CFBundleIdentifier "$BUNDLE_ID"
plist_string CFBundleName "$APP_NAME"
plist_string CFBundleDisplayName "$APP_NAME"
plist_string CFBundlePackageType APPL
plist_string CFBundleShortVersionString 2.0.0
plist_string CFBundleVersion 2.0.0
plist_string LSMinimumSystemVersion 13.0
plist_string NSPrincipalClass NSApplication
plist_string NSDownloadsFolderUsageDescription 'Taildrop으로 받은 파일을 다운로드 폴더에 저장합니다.'
plist_string TSTailscaleBinary "$CLI_PATH"
plist_string TSSocketPath "$SOCKET_PATH"
/usr/bin/plutil -insert LSUIElement -bool true "$INFO_PLIST"
/usr/bin/plutil -lint "$INFO_PLIST" >/dev/null
/bin/chmod 755 "$STAGED_APP" "$CONTENTS" "$CONTENTS/MacOS" "$CONTENTS/MacOS/$APP_NAME"
/bin/chmod 644 "$INFO_PLIST"
/usr/bin/codesign --force --sign - "$STAGED_APP"
/usr/bin/codesign --verify --strict --verbose=1 "$STAGED_APP"

WRITE_AGENT=0
if [ "$MODE" = "install" ] && { [ "$LOGIN_MODE" = "enable" ] || { [ "$LOGIN_MODE" = "preserve" ] && [ "$HAD_AGENT" -eq 1 ]; }; }; then
    WRITE_AGENT=1
    /bin/mkdir -p "$(dirname "$AGENT_PATH")"
    AGENT_TEMP="$(/usr/bin/mktemp "$(dirname "$AGENT_PATH")/.tailscaletray-login.XXXXXX")"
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
RUNNING_BEFORE="$(running_app count)" || fail "현재 실행 중인 앱을 확인할 수 없습니다."
case "$RUNNING_BEFORE" in ''|*[!0-9]*) fail "실행 중인 앱 개수 확인에 실패했습니다." ;; esac
if [ "$MODE" = "build" ] && [ "$RUNNING_BEFORE" -gt 0 ]; then
    fail "dist의 앱이 실행 중이므로 교체하지 않았습니다. 앱 메뉴에서 종료한 뒤 --build-only를 다시 실행해 주세요."
fi
if [ -e "$APP_PATH" ] || [ "$HAD_AGENT" -eq 1 ]; then
    BACKUP_DIR="$(/usr/bin/mktemp -d "$APP_PARENT/TailscaleTray.backup.$(/bin/date +%Y%m%d-%H%M%S).XXXXXX")"
fi
if [ "$HAD_AGENT" -eq 1 ]; then /bin/cp -p "$AGENT_PATH" "$BACKUP_DIR/login-agent.plist"; fi
TX_ACTIVE=1
if [ "$MODE" != "build" ] && [ "$RUNNING_BEFORE" -gt 0 ]; then
    running_app stop >/dev/null || fail "기존 앱을 종료하지 못했습니다. 앱은 교체하지 않았습니다."
    APP_STOPPED=1
fi
if [ "$MODE" = "install" ] && [ "$HAD_AGENT" -eq 1 ]; then
    if /bin/launchctl print "gui/$TASK_UID/$BUNDLE_ID" >/dev/null 2>&1; then
        /bin/launchctl bootout "gui/$TASK_UID/$BUNDLE_ID" || fail "기존 로그인 작업을 해제하지 못했습니다. 앱은 교체하지 않았습니다."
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
TX_ACTIVE=0
say "완료: $APP_PATH"
[ -z "$BACKUP_DIR" ] || say "이전 버전/설정 백업: $BACKUP_DIR"
if [ "$WRITE_AGENT" -eq 1 ]; then
    say '자동 실행을 설정했습니다. 다음 macOS 로그인부터 적용됩니다.'
elif [ "$LOGIN_MODE" = "disable" ]; then
    say '이 앱의 로그인 자동 실행을 해제했습니다.'
fi
if [ "$DO_LAUNCH" -eq 1 ]; then
    /usr/bin/open -g "$APP_PATH" || fail "설치는 완료됐으나 실행하지 못했습니다. Finder에서 앱을 열어 주세요: $APP_PATH"
    say '앱 실행을 요청했습니다. 메뉴 막대에서 연결 상태를 확인해 주세요.'
fi
