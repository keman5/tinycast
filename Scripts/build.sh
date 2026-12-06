#!/bin/bash
# Build Release Tinycast.app with a stable signing identity and replace /Applications/Tinycast.app
# so macOS keeps existing TCC permissions (Accessibility, Automation, etc.) across rebuilds.
# Usage: Scripts/build.sh [--dmg] [--no-install] [--no-launch] [--version <ver>] [--identity <name>]
set -euo pipefail

cd "$(dirname "$0")/.." || exit 1
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

DERIVED="build/DerivedData"
INSTALL_DIR="${INSTALL_DIR:-/Applications}"
INSTALL_APP="${INSTALL_DIR}/Tinycast.app"
BUNDLE_ID="com.abueammar.tinycast"

BUILD_DMG=0
DO_INSTALL=1
DO_LAUNCH=1
MARKETING_VER=""
IDENTITY="${SIGNING_IDENTITY:-}"

usage() {
    cat <<'EOF'
Usage: Scripts/build.sh [options]

Options:
  --dmg               Also package build/Tinycast-<version>.dmg
  --no-install        Build only; do not replace /Applications/Tinycast.app
  --no-launch         Replace /Applications/Tinycast.app without launching it
  --version <ver>     Override MARKETING_VERSION
  --identity <name>   Override code-signing identity
  -h, --help          Show this help
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --dmg) BUILD_DMG=1 ;;
        --no-install) DO_INSTALL=0 ;;
        --no-launch) DO_LAUNCH=0 ;;
        --version)
            MARKETING_VER="${2:?missing value for --version}"
            shift
            ;;
        --identity)
            IDENTITY="${2:?missing value for --identity}"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
    shift
done

valid_identities() {
    security find-identity -p codesigning -v 2>/dev/null \
        | sed -n 's/^[[:space:]]*[0-9]*)[[:space:]]*[A-F0-9]*[[:space:]]*"\(.*\)"$/\1/p'
}

create_self_signed_identity() {
    local name="Tinycast Self-Signed"
    local tmpdir
    tmpdir="$(mktemp -d)"
    trap 'rm -rf "$tmpdir"' RETURN

    echo "▸ Creating '$name' self-signed identity in login keychain…"
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
        -keyout "$tmpdir/key.pem" -out "$tmpdir/cert.pem" \
        -subj "/CN=$name" \
        -addext "basicConstraints=critical,CA:false" \
        -addext "keyUsage=critical,digitalSignature" \
        -addext "extendedKeyUsage=critical,codeSigning" 2>/dev/null

    openssl pkcs12 -export \
        -inkey "$tmpdir/key.pem" -in "$tmpdir/cert.pem" \
        -name "$name" -out "$tmpdir/cert.p12" -passout pass:tinycast

    security import "$tmpdir/cert.p12" -k ~/Library/Keychains/login.keychain-db \
        -P tinycast -A -T /usr/bin/codesign >/dev/null
    echo "$name"
}

resolve_identity() {
    local available
    available="$(valid_identities)"

    if [ -n "$IDENTITY" ]; then
        if ! grep -Fxq "$IDENTITY" <<< "$available"; then
            echo "✗ Signing identity '$IDENTITY' not found in keychain." >&2
            exit 1
        fi
        echo "$IDENTITY"
        return
    fi

    # Reuse the existing installed app's signing identity when available in keychain
    # so the designated requirement stays identical and macOS keeps all TCC grants.
    if [ -d "$INSTALL_APP" ]; then
        local existing_auth
        existing_auth="$(codesign -dvv "$INSTALL_APP" 2>&1 | sed -n 's/^Authority=//p' | head -n 1 || true)"
        if [ -n "$existing_auth" ] && grep -Fxq "$existing_auth" <<< "$available"; then
            echo "$existing_auth"
            return
        fi
    fi

    if grep -Fxq "Tinycast Self-Signed" <<< "$available"; then
        echo "Tinycast Self-Signed"
        return
    fi

    local apple_id
    apple_id="$(grep -E '^(Developer ID Application|Apple Development): ' <<< "$available" | head -n 1 || true)"
    if [ -n "$apple_id" ]; then
        echo "$apple_id"
        return
    fi

    create_self_signed_identity
}

IDENTITY="$(resolve_identity)"
echo "▸ Using signing identity: $IDENTITY"

echo "▸ Building Tinycast.app (Release)…"
XCODEBUILD_ARGS=(
    -project Tinycast.xcodeproj
    -scheme Tinycast
    -configuration Release
    -destination "platform=macOS,arch=$(uname -m)"
    -derivedDataPath "$DERIVED"
    CODE_SIGN_STYLE=Manual
    "CODE_SIGN_IDENTITY=$IDENTITY"
    "OTHER_CODE_SIGN_FLAGS=--timestamp=none"
)
if [ -n "$MARKETING_VER" ]; then
    XCODEBUILD_ARGS+=("MARKETING_VERSION=$MARKETING_VER")
fi

xcodebuild "${XCODEBUILD_ARGS[@]}" -quiet build

BUILT_APP=""
for candidate in \
    "$DERIVED/Build/Products/Release/Tinycast.app" \
    "build/Products/Release/Tinycast.app"
do
    if [ -d "$candidate" ]; then
        BUILT_APP="$candidate"
        break
    fi
done
if [ -z "$BUILT_APP" ]; then
    PRODUCTS_DIR="$(xcodebuild "${XCODEBUILD_ARGS[@]}" -showBuildSettings 2>/dev/null \
        | awk -F ' = ' '/^[[:space:]]*BUILT_PRODUCTS_DIR = / { print $2; exit }')"
    [ -n "$PRODUCTS_DIR" ] && [ -d "$PRODUCTS_DIR/Tinycast.app" ] && BUILT_APP="$PRODUCTS_DIR/Tinycast.app"
fi
if [ -z "$BUILT_APP" ] || [ ! -d "$BUILT_APP" ]; then
    echo "✗ Built app not found" >&2
    exit 1
fi

codesign --verify --deep --strict "$BUILT_APP"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$BUILT_APP/Contents/Info.plist")"
echo "✓ Built Tinycast $VERSION ($BUILT_APP)"

if [ "$BUILD_DMG" -eq 1 ]; then
    DMG="build/Tinycast-${VERSION}.dmg"
    echo "▸ Packaging ${DMG}…"
    Scripts/make-dmg.sh "$BUILT_APP" "$DMG"
    echo "✓ Packaged $DMG"
fi

if [ "$DO_INSTALL" -eq 1 ]; then
    if pgrep -x "Tinycast" >/dev/null 2>&1; then
        echo "▸ Quitting running Tinycast…"
        osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
        for _ in $(seq 1 20); do
            pgrep -x "Tinycast" >/dev/null 2>&1 || break
            sleep 0.2
        done
        if pgrep -x "Tinycast" >/dev/null 2>&1; then
            pkill -x "Tinycast" || true
            sleep 0.3
        fi
    fi

    echo "▸ Installing to ${INSTALL_APP}…"
    STAGE_APP="${INSTALL_DIR}/.Tinycast.app.staging.$$"
    rm -rf "$STAGE_APP"
    ditto "$BUILT_APP" "$STAGE_APP"
    xattr -dr com.apple.quarantine "$STAGE_APP" 2>/dev/null || true
    rm -rf "$INSTALL_APP"
    mv "$STAGE_APP" "$INSTALL_APP"

    codesign --verify --deep --strict "$INSTALL_APP"
    DESIGNATED_REQ="$(codesign -d -r- "$INSTALL_APP" 2>&1 | sed -n 's/^designated => //p' || true)"
    echo "✓ Installed $INSTALL_APP"
    [ -n "$DESIGNATED_REQ" ] && echo "  Designated requirement: $DESIGNATED_REQ"

    if [ "$DO_LAUNCH" -eq 1 ]; then
        echo "▸ Launching Tinycast…"
        open -a "$INSTALL_APP"
    fi
fi
