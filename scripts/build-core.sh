#!/usr/bin/env bash
# Builds the Rust core for iOS device + simulator, generates the Swift
# bindings, and packages everything as app/Frameworks/SignerCore.xcframework.
#
#   ./scripts/build-core.sh            # release (default)
#   PROFILE=dev ./scripts/build-core.sh  # faster, unoptimized
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
export PATH="$HOME/.cargo/bin:$PATH"

PROFILE="${PROFILE:-release}"
PROFILE_DIR="$PROFILE"
[[ "$PROFILE" == "dev" ]] && PROFILE_DIR="debug"

LIB="libsigner_core.a"
DEVICE=aarch64-apple-ios
SIM=aarch64-apple-ios-sim
export IPHONEOS_DEPLOYMENT_TARGET=17.0

rustup target add "$DEVICE" "$SIM" >/dev/null

for target in "$DEVICE" "$SIM"; do
  echo "==> cargo build ($target, $PROFILE)"
  cargo build -p signer-core --profile "$PROFILE" --target "$target"
done

OUT="$ROOT/build/core"
rm -rf "$OUT"
mkdir -p "$OUT/headers" "$OUT/bindings"

echo "==> generating Swift bindings"
cargo run -q -p uniffi-bindgen -- generate \
  --library "target/$DEVICE/$PROFILE_DIR/$LIB" \
  --language swift \
  --out-dir "$OUT/bindings"

cp "$OUT/bindings/signer_coreFFI.h" "$OUT/headers/"
cp "$OUT/bindings/signer_coreFFI.modulemap" "$OUT/headers/module.modulemap"

XCF="$ROOT/app/Frameworks/SignerCore.xcframework"
rm -rf "$XCF"
mkdir -p "$(dirname "$XCF")"
echo "==> creating xcframework"
xcodebuild -create-xcframework \
  -library "target/$DEVICE/$PROFILE_DIR/$LIB" -headers "$OUT/headers" \
  -library "target/$SIM/$PROFILE_DIR/$LIB" -headers "$OUT/headers" \
  -output "$XCF" >/dev/null

mkdir -p "$ROOT/app/Signer/Generated"
cp "$OUT/bindings/signer_core.swift" "$ROOT/app/Signer/Generated/"

echo "==> done: $XCF"
