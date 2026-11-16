#!/usr/bin/env bash
# Builds SignerTestTweak.dylib and a rootless .deb like a real tweak package.
set -euo pipefail
cd "$(dirname "$0")"
OUT=../../build/test-tweak
rm -rf "$OUT" && mkdir -p "$OUT"
CC="xcrun -sdk iphoneos clang -arch arm64 -miphoneos-version-min=15.0"
$CC -dynamiclib substrate-stub.c -o "$OUT/CydiaSubstrate" \
  -install_name /Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate
$CC -dynamiclib -fobjc-arc SignerTestTweak.m "$OUT/CydiaSubstrate" -framework UIKit -framework Foundation \
  -install_name /Library/MobileSubstrate/DynamicLibraries/SignerTestTweak.dylib -o "$OUT/SignerTestTweak.dylib"

# Rootless package layout: /var/jb/Library/MobileSubstrate/DynamicLibraries/
PKG="$OUT/pkg"
mkdir -p "$PKG/data/var/jb/Library/MobileSubstrate/DynamicLibraries" "$PKG/control"
cp "$OUT/SignerTestTweak.dylib" "$PKG/data/var/jb/Library/MobileSubstrate/DynamicLibraries/"
printf '{ Filter = { Bundles = ( "com.apple.UIKit" ); }; }\n' > "$PKG/data/var/jb/Library/MobileSubstrate/DynamicLibraries/SignerTestTweak.plist"
printf 'Package: com.llamajose.signertesttweak\nName: Signer Test Tweak\nVersion: 1.0\nArchitecture: iphoneos-arm64\nDepends: mobilesubstrate\nDescription: Shows an alert to prove injection works.\n' > "$PKG/control/control"
printf '2.0\n' > "$PKG/debian-binary"
(cd "$PKG/control" && tar -czf ../control.tar.gz .)
(cd "$PKG/data" && tar -cJf ../data.tar.xz .)
(cd "$PKG" && rm -f ../SignerTestTweak.deb && ar -rcS ../SignerTestTweak.deb debian-binary control.tar.gz data.tar.xz)
echo "built $OUT/SignerTestTweak.dylib and $OUT/SignerTestTweak.deb"
