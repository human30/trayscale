#!/bin/bash
# Build a Universal (arm64 + x86_64) macOS .dmg installer for Trayscale.
# Never installs, modifies, or restarts tailscaled or the optional routing helper.
set -euo pipefail
umask 022

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
VERSION=""
OUT_DIR="$ROOT_DIR/dist"
SIGN_IDENTITY="${TRAYSCALE_SIGN_IDENTITY:--}"
WORK_DIR=""

say() { printf '%s\n' "$*"; }
fail() { printf 'Error: %s\n' "$*" >&2; exit 1; }
usage() {
    cat <<'USAGE'
Usage: bash script/build_dmg.sh [options]

  --version X.Y.Z   Version string for Info.plist and DMG filename (default: from install.sh)
  --out-dir /path   Output directory for DMG and checksum (default: ./dist)
  --help            Show this help message

Environment:
  TRAYSCALE_SIGN_IDENTITY   Codesign identity (default: "-" for ad-hoc signing)
USAGE
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --version)
            [ "$#" -ge 2 ] && [ -n "$2" ] || fail "Please provide a version after --version."
            VERSION="$2"; shift 2 ;;
        --out-dir)
            [ "$#" -ge 2 ] && [ -n "$2" ] || fail "Please provide a directory after --out-dir."
            OUT_DIR="$2"; shift 2 ;;
        --help|-h) usage; exit 0 ;;
        *) fail "Unknown option: $1 (see --help)" ;;
    esac
done

[ "$(/usr/bin/uname -s)" = "Darwin" ] || fail "Building a macOS .dmg requires macOS."
INSTALLER_VERSION="$(/usr/bin/awk '$1 == "plist_string" && $2 == "CFBundleShortVersionString" { print $3; exit }' "$ROOT_DIR/install.sh")"
HELPER_VERSION="$(/usr/bin/sed -n 's/.*RouteHelperStatus(helperVersion: "\([^"]*\)").*/\1/p' "$ROOT_DIR/TrayscaleRouteHelper.swift" | /usr/bin/head -n 1)"
[ -n "$INSTALLER_VERSION" ] || fail "Unable to read version from install.sh."
[ -n "$HELPER_VERSION" ] || fail "Unable to read helperVersion from TrayscaleRouteHelper.swift."
if [ -z "$VERSION" ]; then
    VERSION="$INSTALLER_VERSION"
fi
VERSION="${VERSION#v}"
case "$VERSION" in
    *[!0-9A-Za-z._-]*|'') fail "Invalid version string: $VERSION" ;;
esac
# Prevent releasing a DMG whose app version disagrees with the bundled helper
# binary (which would permanently show "Helper Update Needed").
[ "$VERSION" = "$INSTALLER_VERSION" ] || fail "Version mismatch: --version ($VERSION) != install.sh ($INSTALLER_VERSION)."
[ "$VERSION" = "$HELPER_VERSION" ] || fail "Version mismatch: --version ($VERSION) != TrayscaleRouteHelper.swift ($HELPER_VERSION)."
BUNDLE_VERSION="${VERSION%%-*}"
[[ "$BUNDLE_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "CFBundleVersion must be numeric dotted X.Y.Z: $BUNDLE_VERSION"

cleanup() {
    [ -z "$WORK_DIR" ] || /bin/rm -rf "$WORK_DIR"
}
trap cleanup EXIT

# Some Apple Silicon Command Line Tools ship an arm-only compatibility
# archive. Prefer a complete local Xcode for this build in that case,
# without changing xcode-select or overriding an explicit DEVELOPER_DIR.
CLT="/Library/Developer/CommandLineTools"
XCODE="/Applications/Xcode.app/Contents/Developer"
COMPAT="usr/lib/swift/macosx/libswiftCompatibilityPacks.a"
if [ -z "${DEVELOPER_DIR:-}" ] && [ "$(/usr/bin/xcode-select -p)" = "$CLT" ] &&
   [ -f "$CLT/$COMPAT" ] && ! /usr/bin/lipo "$CLT/$COMPAT" -verify_arch x86_64 &&
   [ -f "$XCODE/Toolchains/XcodeDefault.xctoolchain/$COMPAT" ] &&
   /usr/bin/lipo "$XCODE/Toolchains/XcodeDefault.xctoolchain/$COMPAT" -verify_arch x86_64; then
    say "Using Xcode for Universal Swift compatibility libraries."
    export DEVELOPER_DIR="$XCODE"
fi

SDK_PATH="$(/usr/bin/xcrun --sdk macosx --show-sdk-path)" || fail "macOS SDK not found."
WORK_DIR="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/trayscale-dmg.XXXXXX")"
/bin/mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd -P)"

APP_DIR="$WORK_DIR/dmg-root/Trayscale.app"
CONTENTS="$APP_DIR/Contents"
/bin/mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources" "$WORK_DIR/bin"

for arch in arm64 x86_64; do
    say "Compiling Trayscale ($arch, macOS 13+)..."
    /usr/bin/xcrun swiftc -swift-version 5 -parse-as-library -O \
        -sdk "$SDK_PATH" -target "${arch}-apple-macosx13.0" \
        -framework Cocoa -framework UserNotifications \
        "$ROOT_DIR/Trayscale.swift" "$ROOT_DIR/TrayscaleCore.swift" \
        "$ROOT_DIR/RouteHelperProtocol.swift" "$ROOT_DIR/RouteHelperClient.swift" \
        -o "$WORK_DIR/bin/Trayscale.${arch}"

    say "Compiling TrayscaleRouteHelper ($arch, macOS 13+)..."
    /usr/bin/xcrun swiftc -swift-version 5 -parse-as-library -O \
        -sdk "$SDK_PATH" -target "${arch}-apple-macosx13.0" \
        -framework SystemConfiguration -framework IOKit \
        "$ROOT_DIR/RoutePolicy.swift" "$ROOT_DIR/RouteHelperProtocol.swift" \
        "$ROOT_DIR/TrayscaleCore.swift" "$ROOT_DIR/TrayscaleRouteHelper.swift" \
        -o "$WORK_DIR/bin/TrayscaleRouteHelper.${arch}"
done

say "Creating Universal binaries (arm64 + x86_64)..."
/usr/bin/lipo -create "$WORK_DIR/bin/Trayscale.arm64" "$WORK_DIR/bin/Trayscale.x86_64" \
    -output "$CONTENTS/MacOS/Trayscale"
/usr/bin/lipo -create "$WORK_DIR/bin/TrayscaleRouteHelper.arm64" "$WORK_DIR/bin/TrayscaleRouteHelper.x86_64" \
    -output "$CONTENTS/Resources/TrayscaleRouteHelper"

/usr/bin/lipo -archs "$CONTENTS/MacOS/Trayscale" | /usr/bin/grep -q 'arm64' || fail "Trayscale missing arm64 slice."
/usr/bin/lipo -archs "$CONTENTS/MacOS/Trayscale" | /usr/bin/grep -q 'x86_64' || fail "Trayscale missing x86_64 slice."
/usr/bin/lipo -archs "$CONTENTS/Resources/TrayscaleRouteHelper" | /usr/bin/grep -q 'arm64' || fail "Helper missing arm64 slice."
/usr/bin/lipo -archs "$CONTENTS/Resources/TrayscaleRouteHelper" | /usr/bin/grep -q 'x86_64' || fail "Helper missing x86_64 slice."

/bin/cp -X "$ROOT_DIR/script/install_route_helper.sh" "$CONTENTS/Resources/install_route_helper.sh"
/bin/cp -X "$ROOT_DIR/script/uninstall_route_helper.sh" "$CONTENTS/Resources/uninstall_route_helper.sh"
/bin/chmod 755 "$CONTENTS/MacOS/Trayscale" "$CONTENTS/Resources/TrayscaleRouteHelper" \
    "$CONTENTS/Resources/install_route_helper.sh" "$CONTENTS/Resources/uninstall_route_helper.sh"

say "Generating AppIcon.icns..."
/usr/bin/swift "$ROOT_DIR/script/generate_icon.swift" "$WORK_DIR/AppIcon.iconset"
/usr/bin/iconutil -c icns "$WORK_DIR/AppIcon.iconset" -o "$CONTENTS/Resources/AppIcon.icns"
/bin/chmod 644 "$CONTENTS/Resources/AppIcon.icns"

# Deliberately omit TSTailscaleBinary in the Universal DMG so RuntimeConfiguration
# auto-detects /opt/homebrew/bin/tailscale (Apple Silicon) or /usr/local/bin/tailscale (Intel).
INFO_PLIST="$CONTENTS/Info.plist"
/usr/bin/plutil -create xml1 "$INFO_PLIST"
plist_string() { /usr/bin/plutil -insert "$1" -string "$2" "$INFO_PLIST"; }
plist_string CFBundleExecutable "Trayscale"
plist_string CFBundleIconFile "AppIcon"
plist_string CFBundleIdentifier "local.trayscale.app"
plist_string CFBundleName "Trayscale"
plist_string CFBundleDisplayName "Trayscale"
plist_string CFBundlePackageType "APPL"
plist_string CFBundleShortVersionString "$VERSION"
plist_string CFBundleVersion "$BUNDLE_VERSION"
plist_string LSMinimumSystemVersion "13.0"
plist_string NSPrincipalClass "NSApplication"
plist_string NSDownloadsFolderUsageDescription "Save files received via Taildrop to your Downloads folder."
plist_string TSSocketPath "/var/run/tailscaled.socket"
/usr/bin/plutil -insert LSUIElement -bool true "$INFO_PLIST"
/usr/bin/plutil -lint "$INFO_PLIST" >/dev/null
/bin/chmod 644 "$INFO_PLIST"

say "Signing app and helper (identity: $SIGN_IDENTITY)..."
/usr/bin/codesign --force --sign "$SIGN_IDENTITY" "$CONTENTS/Resources/TrayscaleRouteHelper"
/usr/bin/codesign --verify --strict --verbose=1 "$CONTENTS/Resources/TrayscaleRouteHelper"
/usr/bin/codesign --force --sign "$SIGN_IDENTITY" "$APP_DIR"
/usr/bin/codesign --verify --strict --verbose=1 "$APP_DIR"

/bin/ln -s /Applications "$WORK_DIR/dmg-root/Applications"

DMG_NAME="Trayscale-${VERSION}-universal.dmg"
DMG_PATH="$WORK_DIR/$DMG_NAME"

say "Packaging $DMG_NAME..."
if /usr/sbin/diskutil image create from --help 2>&1 | /usr/bin/grep -- '--volumeName' >/dev/null; then
    /usr/sbin/diskutil image create from --volumeName "Trayscale ${VERSION}" --format UDZO \
        "$WORK_DIR/dmg-root" "$DMG_PATH" >/dev/null
else
    /usr/bin/hdiutil create -volname "Trayscale ${VERSION}" -srcfolder "$WORK_DIR/dmg-root" \
        -format UDZO -imagekey zlib-level=9 "$DMG_PATH" >/dev/null
fi
/usr/bin/hdiutil verify "$DMG_PATH" >/dev/null

(cd "$WORK_DIR" && /usr/bin/shasum -a 256 "$DMG_NAME" > "${DMG_NAME}.sha256")
/bin/mv -f "$DMG_PATH" "$DMG_PATH.sha256" "$OUT_DIR/"
say "Built: $OUT_DIR/$DMG_NAME"
say "SHA256: $(cat "$OUT_DIR/$DMG_NAME.sha256")"
