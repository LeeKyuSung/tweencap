#!/bin/bash
#
# Builds build/Tweencap.app. Running it again gives the same result.
#
#   scripts/build-app.sh
#   SIGN_ID="-" scripts/build-app.sh     # force ad-hoc signing (camera and microphone permission reset on every build)
#
# Signing identity, in order: $SIGN_ID, a "Developer ID Application" certificate (for distribution; then notarize with
# scripts/notarize.sh), an "Apple Development" certificate (runs on this Mac), ad-hoc.
#
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

NAME="Tweencap"
BUNDLE_ID="${BUNDLE_ID:-kr.leekyusung.tweencap}"
VERSION="0.1.2"
BUILD_NUMBER="3"
APP="$ROOT/build/$NAME.app"
ENT="$ROOT/build/$NAME.entitlements"

# Ad-hoc signatures change with every build, so macOS treats each build as a new app and resets camera and
# microphone permission. A real certificate avoids that.
SIGN_ID="${SIGN_ID:-}"
if [ -z "$SIGN_ID" ]; then
  IDS="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  SIGN_ID="$(awk -F'"' '/Developer ID Application/ {print $2; exit}' <<<"$IDS")"
  [ -z "$SIGN_ID" ] && SIGN_ID="$(awk -F'"' '/Apple Development/ {print $2; exit}' <<<"$IDS")"
fi
SIGN_ID="${SIGN_ID:--}"
# Notarization needs a secure timestamp; other identities sign without one (no network needed)
TIMESTAMP="--timestamp=none"
case "$SIGN_ID" in "Developer ID Application"*) TIMESTAMP="--timestamp" ;; esac

# Syphon.framework for the OBS output (build/Syphon). Skipped when already built.
"$ROOT/scripts/build-syphon.sh"

swift build -c release --product "$NAME"
BIN="$(swift build -c release --show-bin-path)/$NAME"

# The commit this build comes from goes into Info.plist ("-dirty" with uncommitted changes); notarize.sh only
# releases a build of a clean HEAD
COMMIT="$(git -C "$ROOT" rev-parse HEAD 2>/dev/null || echo unknown)"
if [ -n "$(git -C "$ROOT" status --porcelain 2>/dev/null || true)" ]; then
  COMMIT="$COMMIT-dirty"
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN" "$APP/Contents/MacOS/$NAME"
# Debug symbols go to a dSYM kept per version (build/dSYM) and are stripped from the shipped binary, which also
# removes this Mac's source paths (/Users/...) from it
DSYM="$ROOT/build/dSYM/$NAME-$VERSION-$BUILD_NUMBER.dSYM"
mkdir -p "$ROOT/build/dSYM"
rm -rf "$DSYM"
dsymutil "$BIN" -o "$DSYM"
strip -S "$APP/Contents/MacOS/$NAME"
# grep -c reads everything (grep -q would stop early and make strings die of SIGPIPE under pipefail)
if strings - "$APP/Contents/MacOS/$NAME" | grep -c "$ROOT" >/dev/null; then
  echo "WARNING: the binary still contains source paths under $ROOT" >&2
fi
ditto "$ROOT/build/Syphon/Syphon.framework" "$APP/Contents/Frameworks/Syphon.framework"
cp "$ROOT/LICENSE" "$APP/Contents/Resources/LICENSE.txt"
cp "$ROOT/THIRD_PARTY_NOTICES.md" "$APP/Contents/Resources/THIRD_PARTY_NOTICES.md"

CAMERA_EN="Tweencap needs camera access to receive the capture card picture (macOS treats capture cards as cameras)."
MIC_EN="Tweencap needs microphone access to play the capture card's audio."
CAMERA_KO="캡처보드 화면을 받으려면 카메라 권한이 필요합니다(맥은 캡처보드를 카메라로 봅니다)."
MIC_KO="캡처보드 소리를 재생하려면 마이크 권한이 필요합니다."

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleName</key><string>${NAME}</string>
	<key>CFBundleDisplayName</key><string>${NAME}</string>
	<key>CFBundleExecutable</key><string>${NAME}</string>
	<key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
	<key>CFBundleShortVersionString</key><string>${VERSION}</string>
	<key>CFBundleVersion</key><string>${BUILD_NUMBER}</string>
	<key>TweencapSourceCommit</key><string>${COMMIT}</string>
	<key>CFBundleDevelopmentRegion</key><string>en</string>
	<key>NSHumanReadableCopyright</key><string>Copyright © 2026 Kyusung Lee. Licensed under the GNU GPL v3.0.</string>
	<key>LSMinimumSystemVersion</key><string>26.0</string>
	<key>NSHighResolutionCapable</key><true/>
	<key>LSApplicationCategoryType</key><string>public.app-category.games</string>
	<key>LSSupportsGameMode</key><true/>
	<key>NSCameraUsageDescription</key><string>${CAMERA_EN}</string>
	<key>NSMicrophoneUsageDescription</key><string>${MIC_EN}</string>
</dict>
</plist>
EOF
plutil -lint "$APP/Contents/Info.plist" >/dev/null

# Localized permission prompts (the system picks the language)
mkdir -p "$APP/Contents/Resources/en.lproj" "$APP/Contents/Resources/ko.lproj"
printf '"NSCameraUsageDescription" = "%s";\n"NSMicrophoneUsageDescription" = "%s";\n' "$CAMERA_EN" "$MIC_EN" \
  > "$APP/Contents/Resources/en.lproj/InfoPlist.strings"
printf '"NSCameraUsageDescription" = "%s";\n"NSMicrophoneUsageDescription" = "%s";\n' "$CAMERA_KO" "$MIC_KO" \
  > "$APP/Contents/Resources/ko.lproj/InfoPlist.strings"
plutil -lint "$APP/Contents/Resources/en.lproj/InfoPlist.strings" "$APP/Contents/Resources/ko.lproj/InfoPlist.strings" >/dev/null

# Under the hardened runtime, camera and microphone need entitlements. Without them access is denied without a prompt
# and the state sticks.
# Ad-hoc signatures have no team ID, so the embedded Syphon.framework can fail library validation; it is turned off for
# ad-hoc builds only.
LIBVAL=""
[ "$SIGN_ID" = "-" ] && LIBVAL="<key>com.apple.security.cs.disable-library-validation</key><true/>"
cat > "$ENT" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.security.device.camera</key><true/>
	<key>com.apple.security.device.audio-input</key><true/>
	${LIBVAL}
</dict>
</plist>
EOF
plutil -lint "$ENT" >/dev/null

# Sign from the inside out (framework first) with the same identity
codesign --force --options runtime $TIMESTAMP --sign "$SIGN_ID" "$APP/Contents/Frameworks/Syphon.framework"
codesign --force --options runtime $TIMESTAMP --entitlements "$ENT" --sign "$SIGN_ID" --identifier "$BUNDLE_ID" "$APP"
codesign --verify --strict --deep "$APP"
SIGNED_ENT="$(codesign -d --entitlements - "$APP" 2>&1)"
grep -q 'com.apple.security.device.camera' <<<"$SIGNED_ENT" \
  || { echo "FATAL: camera entitlement missing from the signature" >&2; exit 1; }

echo "OK  $APP (version $VERSION, commit $COMMIT, signed with: $SIGN_ID)"
echo "    dSYM $DSYM"
