#!/bin/bash
#
# Notarizes build/Tweencap.app and packages it as a notarized DMG (build/Tweencap-VERSION.dmg).
#
#   scripts/build-app.sh                 # must be signed with a "Developer ID Application" certificate
#   scripts/notarize.sh [PROFILE]        # PROFILE: notarytool keychain profile (default: $NOTARY_PROFILE or "tweencap-notary")
#
# It only releases what is committed: the working tree must be clean, the app must have been built from HEAD, and
# the version's tag must not exist on the remote yet. Each notarization waits at most $NOTARY_TIMEOUT (default 30m).
#
# Store the credentials once (App Store Connect API key or Apple ID + app-specific password), for example:
#   xcrun notarytool store-credentials tweencap-notary --key AuthKey_XXXXXXXXXX.p8 --key-id XXXXXXXXXX --issuer <issuer-uuid>
#
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

NAME="Tweencap"
PROFILE="${1:-${NOTARY_PROFILE:-tweencap-notary}}"
NOTARY_TIMEOUT="${NOTARY_TIMEOUT:-30m}"
APP="$ROOT/build/$NAME.app"
[ -d "$APP" ] || { echo "FATAL: $APP not found — run scripts/build-app.sh first" >&2; exit 1; }

PLIST="$APP/Contents/Info.plist"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST")"
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$PLIST")"
BUILT_FROM="$(/usr/libexec/PlistBuddy -c 'Print :TweencapSourceCommit' "$PLIST" 2>/dev/null || true)"

if [ -n "$(git -C "$ROOT" status --porcelain)" ]; then
  echo "FATAL: the working tree has uncommitted changes — commit them, then run scripts/build-app.sh again" >&2
  exit 1
fi
HEAD="$(git -C "$ROOT" rev-parse HEAD)"
if [ "$BUILT_FROM" != "$HEAD" ]; then
  echo "FATAL: $APP was built from '${BUILT_FROM:-an unknown commit}', not HEAD $HEAD — run scripts/build-app.sh again" >&2
  exit 1
fi
if ! TAGS="$(git -C "$ROOT" ls-remote --tags origin "refs/tags/v$VERSION")"; then
  echo "FATAL: could not reach the remote to check whether v$VERSION is already released" >&2
  exit 1
fi
if [ -n "$TAGS" ]; then
  echo "FATAL: v$VERSION is already released (the tag exists on the remote) — raise VERSION in scripts/build-app.sh" >&2
  exit 1
fi

# Read all of codesign's output (an early-exiting awk would make codesign die of SIGPIPE under pipefail). An unsigned
# app makes codesign fail; "|| true" lets the check below say so instead of the script ending silently.
SIGNER="$(codesign -dvv "$APP" 2>&1 | awk -F= '/^Authority=/ && !found {print $2; found=1}' || true)"
case "$SIGNER" in
  "Developer ID Application"*) ;;
  *) echo "FATAL: $APP is signed by '$SIGNER', not a Developer ID Application certificate" >&2; exit 1 ;;
esac

ZIP="$ROOT/build/$NAME-$VERSION.zip"
DMG="$ROOT/build/$NAME-$VERSION.dmg"

# Submits a file, waits up to $NOTARY_TIMEOUT, and stops with Apple's log unless the result is Accepted
notarize() {
  local file="$1" out id status
  # stdout is the JSON result; progress and errors go to stderr (shown as they come)
  out="$(xcrun notarytool submit "$file" --keychain-profile "$PROFILE" --wait --timeout "$NOTARY_TIMEOUT" \
         --output-format json || true)"
  id="$(plutil -extract id raw -o - - <<<"$out" 2>/dev/null || true)"
  status="$(plutil -extract status raw -o - - <<<"$out" 2>/dev/null || true)"
  echo "notarytool: $(basename "$file") ${status:-no result} ${id}"
  if [ "$status" != "Accepted" ]; then
    echo "$out" >&2
    if [ -n "$id" ]; then xcrun notarytool log "$id" --keychain-profile "$PROFILE" >&2 || true; fi
    echo "FATAL: notarization of $(basename "$file") did not succeed" >&2
    exit 1
  fi
}

# 1. Notarize the app and staple the ticket to it (so it also opens offline once copied out of the DMG)
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
notarize "$ZIP"
xcrun stapler staple "$APP"
rm -f "$ZIP"

# 2. Package, sign and notarize the DMG
STAGE="$ROOT/build/dmg-stage"
rm -rf "$STAGE" "$DMG"
mkdir -p "$STAGE"
ditto --noextattr "$APP" "$STAGE/$NAME.app"   # no quarantine or other attributes from this Mac
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "$NAME" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGE"
# Without --identifier, codesign derives it from the file name ("Tweencap-0")
codesign --force --timestamp --sign "$SIGNER" --identifier "$BUNDLE_ID.dmg" "$DMG"
notarize "$DMG"
xcrun stapler staple "$DMG"

spctl --assess --type open --context context:primary-signature -v "$DMG"
SHA256="$(shasum -a 256 "$DMG" | awk '{print $1}')"
echo "OK  $DMG"
echo "    commit  $HEAD"
echo "    sha256  $SHA256"
echo "Release this exact commit: gh release create v$VERSION \"$DMG\" --target $HEAD --title \"Tweencap $VERSION\" --notes-file <notes>"
