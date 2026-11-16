#!/usr/bin/env bash
# Rebuilds core/assets/libellekit.dylib, the CydiaSubstrate-compatible hooking
# library bundled into apps that get tweaks injected.
# ElleKit: https://github.com/evelyneee/ellekit (BSD-3-Clause), pinned below.
set -euo pipefail
COMMIT="${ELLEKIT_COMMIT:-1017a0d}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
git clone -q https://github.com/evelyneee/ellekit "$WORK/ellekit"
cd "$WORK/ellekit"
git checkout -q "$COMMIT"
xcodebuild -scheme ellekit BUILD_DIR="build/" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" IPHONEOS_DEPLOYMENT_TARGET=15.0 -configuration Release \
  -destination 'generic/platform=iOS' -quiet
OUT="$ROOT/core/assets/libellekit.dylib"
lipo build/Release-iphoneos/libellekit.dylib -thin arm64 -output "$OUT"
install_name_tool -id @rpath/libellekit.dylib "$OUT" 2>/dev/null
cp LICENSE "$ROOT/core/assets/ELLEKIT-LICENSE.txt"
echo "built $OUT from ellekit $COMMIT"
