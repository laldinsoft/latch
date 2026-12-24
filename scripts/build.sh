#!/bin/bash
# Builds dist/Latch.app.
#   LATCH_ARCHS     "host" for a faster single-architecture build; the default is universal.
#   LATCH_CONFIG    "release" (default) or "debug". Only debug builds have --lock-for.
#   LATCH_DIST      the folder for Latch.app, relative to the repository (default: dist).
#   LATCH_SIGNING_IDENTITY
#                   "-" (default) signs ad hoc; any codesign identity name; or "developer-id"
#                   for the only "Developer ID Application" identity in the keychain.
#
# macOS records an Accessibility grant against the app's designated requirement. For an ad hoc
# signature that is the exact build, so every rebuild needs the grant again; for a Developer ID
# signature it is the bundle id and the team, so the grant survives rebuilds (Apple TN3127).
set -euo pipefail
cd "$(dirname "$0")/.."
ARCHS="${LATCH_ARCHS:-universal}"
case "$ARCHS" in universal) ARCHS="arm64 x86_64" ;; host) ARCHS="$(uname -m)" ;; esac
FLAGS=(); for a in $ARCHS; do FLAGS+=(--arch "$a"); done
CONFIG="${LATCH_CONFIG:-release}"
case "$CONFIG" in release|debug) ;; *) echo "LATCH_CONFIG must be release or debug, not '$CONFIG'." >&2; exit 1 ;; esac

IDENTITY="${LATCH_SIGNING_IDENTITY:--}"
if [[ "$IDENTITY" == developer-id ]]; then
    IDENTITIES="$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application: .*\)"/\1/p' | sort -u)"
    case "$(printf '%s' "$IDENTITIES" | grep -c .)" in
        1) IDENTITY="$IDENTITIES" ;;
        0) echo "No Developer ID Application certificate in the keychain." >&2; exit 1 ;;
        *) echo "Several Developer ID identities found; set LATCH_SIGNING_IDENTITY to one of:" >&2
           echo "$IDENTITIES" >&2; exit 1 ;;
    esac
fi

swift build -c "$CONFIG" "${FLAGS[@]}"
BIN_DIR="$(swift build -c "$CONFIG" "${FLAGS[@]}" --show-bin-path)"
APP="$PWD/${LATCH_DIST:-dist}/Latch.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Latch" "$APP/Contents/MacOS/Latch"
cp Resources/Info.plist "$APP/Contents/Info.plist"
[ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# Release builds must never carry the debug-only flag.
if [[ "$CONFIG" == release ]] && grep -q -a -- "--lock-for" "$APP/Contents/MacOS/Latch"; then
    echo "The release binary contains --lock-for; it must be debug-only." >&2
    exit 1
fi

SIGN=(--force --sign "$IDENTITY" --options runtime --entitlements Resources/Latch.entitlements)
[[ "$IDENTITY" == - ]] || SIGN+=(--timestamp)
/usr/bin/codesign "${SIGN[@]}" "$APP"
/usr/bin/codesign --verify --strict "$APP"
echo "Built $APP ($CONFIG, $(lipo -archs "$APP/Contents/MacOS/Latch"), signed: $IDENTITY)"
