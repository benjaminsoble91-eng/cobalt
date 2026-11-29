#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
SDK=${SDK:-/home/claude/sdks/iPhoneOS16.5.sdk}
LDID=${LDID:-ldid}
OUT=build; rm -rf $OUT; APP=$OUT/Payload/Shelf.app; mkdir -p $APP
clang -target arm64-apple-ios15.0 -isysroot $SDK -fuse-ld=lld -fobjc-arc -O2 -Wall -Wno-unused-function \
  -Werror=objc-method-access -Werror=implicit-function-declaration -Werror=incompatible-pointer-types \
  -framework UIKit -framework Foundation -framework Security -framework QuartzCore -framework CoreGraphics \
  src/SFCore.m src/SFUI.m src/main.m -o $APP/Shelf
cp res/Info.plist res/AppIcon*.png $APP/
plutil -convert binary1 $APP/Info.plist 2>/dev/null || true
$LDID -S $APP/Shelf   # Benstore re-signs with your Apple ID on install
(cd $OUT && zip -qry Shelf.ipa Payload)
echo "built $OUT/Shelf.ipa ($(du -h $OUT/Shelf.ipa | cut -f1))"
