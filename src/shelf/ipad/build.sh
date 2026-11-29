#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
SDK=${SDK:-/home/claude/sdks/iPhoneOS16.5.sdk}
LDID=${LDID:-ldid}
CC="clang -target arm64-apple-ios15.0 -isysroot $SDK -fuse-ld=lld -fobjc-arc -O2 -Wall -Wno-unused-function -Werror=objc-method-access -Werror=implicit-function-declaration"
OUT=build; rm -rf $OUT; mkdir -p $OUT
COMMON="src/SHCommon.m"
$CC -framework Foundation -framework MobileCoreServices $COMMON src/SHDecrypt.m src/SHStore.m src/shelfd.m -o $OUT/shelfd
$CC -framework Foundation $COMMON src/shelfctl.m -o $OUT/shelfctl
$CC -dynamiclib -framework Foundation -install_name /var/jb/Library/MobileSubstrate/DynamicLibraries/ShelfHooks.dylib hooks/ShelfHooks.m -o $OUT/ShelfHooks.dylib
$CC -dynamiclib -framework Foundation -framework UIKit -install_name /var/jb/Library/MobileSubstrate/DynamicLibraries/ShelfConfirm.dylib hooks/ShelfConfirm.m -o $OUT/ShelfConfirm.dylib
# Settings pane (PreferenceLoader bundle)
PB=$OUT/ShelfPrefs.bundle; mkdir -p $PB
$CC -bundle -I${THEOS:-/home/claude/theos}/vendor/include -F$SDK/System/Library/PrivateFrameworks -framework Preferences -framework UIKit -framework Foundation \
    $COMMON prefs/ShelfRootListController.m prefs/ShelfPopularController.m -o $PB/ShelfPrefs
cp prefs/Resources/* $PB/
$LDID -S $PB/ShelfPrefs
$LDID -Ssrc/entitlements.plist $OUT/shelfd
$LDID -Ssrc/entitlements.plist $OUT/shelfctl
$LDID -S $OUT/ShelfHooks.dylib
$LDID -S $OUT/ShelfConfirm.dylib
# rootless layout: everything lives under /var/jb
R=$OUT/root; J=$R/var/jb
mkdir -p $J/Library/PreferenceBundles $J/Library/PreferenceLoader/Preferences
cp -R $PB $J/Library/PreferenceBundles/
cp prefs/entry.plist $J/Library/PreferenceLoader/Preferences/ShelfPrefs.plist
mkdir -p $R/DEBIAN $J/usr/libexec $J/usr/bin $J/Library/LaunchDaemons $J/Library/MobileSubstrate/DynamicLibraries $J/usr/share/shelf
cp layout/DEBIAN/* $R/DEBIAN/
cp layout/Library/LaunchDaemons/com.mymculture.shelfd.plist $J/Library/LaunchDaemons/
cp $OUT/shelfd $J/usr/libexec/; cp $OUT/shelfctl $J/usr/bin/
cp $OUT/ShelfHooks.dylib hooks/ShelfHooks.plist $J/Library/MobileSubstrate/DynamicLibraries/
cp $OUT/ShelfConfirm.dylib hooks/ShelfConfirm.plist $J/Library/MobileSubstrate/DynamicLibraries/
[ -f icon.png ] && cp icon.png $J/usr/share/shelf/icon.png || { grep -v '^Icon:' $R/DEBIAN/control > $R/DEBIAN/control.tmp && mv $R/DEBIAN/control.tmp $R/DEBIAN/control; }
VER=$(grep '^Version:' $R/DEBIAN/control | cut -d' ' -f2)
SIZE=$(du -sk $J | cut -f1); echo "Installed-Size: $SIZE" >> $R/DEBIAN/control
dpkg-deb -Zxz --root-owner-group -b $R $OUT/com.mymculture.shelf_${VER}_iphoneos-arm64.deb >/dev/null
echo "built $OUT/com.mymculture.shelf_${VER}_iphoneos-arm64.deb"
