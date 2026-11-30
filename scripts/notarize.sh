#!/bin/bash
#
# Notarizes build/Tweencap.app and packages it as a notarized DMG (build/Tweencap-VERSION.dmg).
#
#   scripts/build-app.sh                 # must be signed with a "Developer ID Application" certificate
#   scripts/notarize.sh [PROFILE]        # PROFILE: notarytool keychain profile (default: $NOTARY_PROFILE or "tweencap-notary")
#
# Store the credentials once (App Store Connect API key or Apple ID + app-specific password), for example:
#   xcrun notarytool store-credentials tweencap-notary --key AuthKey_XXXXXXXXXX.p8 --key-id XXXXXXXXXX --issuer <issuer-uuid>
#
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

NAME="Tweencap"
PROFILE="${1:-${NOTARY_PROFILE:-tweencap-notary}}"
APP="$ROOT/build/$NAME.app"
[ -d "$APP" ] || { echo "FATAL: $APP not found — run scripts/build-app.sh first" >&2; exit 1; }

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
# Read all of codesign's output (an early-exiting awk would make codesign die of SIGPIPE under pipefail)
SIGNER="$(codesign -dvv "$APP" 2>&1 | awk -F= '/^Authority=/ && !found {print $2; found=1}')"
case "$SIGNER" in
  "Developer ID Application"*) ;;
  *) echo "FATAL: $APP is signed by '$SIGNER', not a Developer ID Application certificate" >&2; exit 1 ;;
esac

ZIP="$ROOT/build/$NAME-$VERSION.zip"
DMG="$ROOT/build/$NAME-$VERSION.dmg"

# 1. Notarize the app and staple the ticket to it (so it also opens offline once copied out of the DMG)
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait
xcrun stapler staple "$APP"
rm -f "$ZIP"

# 2. Package, sign and notarize the DMG
STAGE="$ROOT/build/dmg-stage"
rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/$NAME.app"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "$NAME" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGE"
codesign --force --timestamp --sign "$SIGNER" "$DMG"
xcrun notarytool submit "$DMG" --keychain-profile "$PROFILE" --wait
xcrun stapler staple "$DMG"

spctl --assess --type open --context context:primary-signature -v "$DMG"
echo "OK  $DMG"
