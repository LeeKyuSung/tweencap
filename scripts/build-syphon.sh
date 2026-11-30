#!/bin/bash
#
# Builds Syphon.framework from source (build/Syphon/Syphon.framework). Skips the build if the same revision exists.
# Tweencap uses it to send frames to OBS (Syphon Metal server, BSD license). build-app.sh calls this first.
#
#   scripts/build-syphon.sh
#
# Needs Xcode 26 and the Metal Toolchain. Syphon contains Metal shaders, and since Xcode 26 the Metal Toolchain is a
# separate download; without it the build fails (once: xcodebuild -downloadComponent MetalToolchain).
#
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

REPO="https://github.com/Syphon/Syphon-Framework.git"
REV="f4761677a45b8034a3c2069ec0f3d2553da81fba"   # pinned revision of main
SRC="$ROOT/build/syphon-src"
SYM="$ROOT/build/syphon-build"
OUT="$ROOT/build/Syphon"
STAMP="$OUT/.rev"

if [ -f "$STAMP" ] && [ "$(cat "$STAMP")" = "$REV" ] && [ -e "$OUT/Syphon.framework/Syphon" ]; then
  echo "OK  $OUT/Syphon.framework (already built)"
  exit 0
fi

if [ ! -d "$SRC/.git" ]; then
  rm -rf "$SRC"
  git clone -q "$REPO" "$SRC"
fi
git -C "$SRC" cat-file -e "$REV^{commit}" 2>/dev/null || git -C "$SRC" fetch -q origin
git -C "$SRC" checkout -q --detach "$REV"

rm -rf "$SYM"
LOG="$ROOT/build/syphon-build.log"
if ! xcodebuild -project "$SRC/Syphon.xcodeproj" -target Syphon -configuration Release \
     ARCHS=arm64 ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO SYMROOT="$SYM" build >"$LOG" 2>&1; then
  grep -E 'error:' "$LOG" | sort -u | head -5 >&2
  echo "FATAL: Syphon build failed ($LOG). Without the Metal Toolchain: xcodebuild -downloadComponent MetalToolchain" >&2
  exit 1
fi

rm -rf "$OUT"
mkdir -p "$OUT"
ditto "$SYM/Release/Syphon.framework" "$OUT/Syphon.framework"
cp "$SRC/License.txt" "$OUT/Syphon-License.txt"
echo "$REV" >"$STAMP"
echo "OK  $OUT/Syphon.framework ($REV)"
