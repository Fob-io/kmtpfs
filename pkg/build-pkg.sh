#!/bin/sh
# Builds Kindle-Mount-<version>.pkg: kmtpfs + kindle-mount watcher + LaunchAgent for all users.
# libusb and libmtp are built from their release tarballs as universal (arm64 + x86_64) dylibs for macOS 15+
# (FUSE-T's own floor) and shipped inside the pkg. The official, notarized FUSE-T installer is shipped unchanged
# and run by preinstall only when FUSE-T is missing (FUSE-T licence: free for non-commercial use, notice kept).
# Needs: Xcode Command Line Tools, pkg-config, FUSE-T. Usage: pkg/build-pkg.sh   (output in pkg/)
set -eu
VERSION=0.2.1
MINOS=15.0
ARCHS="-arch arm64 -arch x86_64"
LIBUSB_URL=https://github.com/libusb/libusb/releases/download/v1.0.30/libusb-1.0.30.tar.bz2
LIBUSB_SHA=fea36f34f9156400209595e300840767ab1a385ede1dc7ee893015aea9c6dbaf
LIBMTP_URL=https://downloads.sourceforge.net/project/libmtp/libmtp/1.1.23/libmtp-1.1.23.tar.gz
LIBMTP_SHA=74a2b6e8cb4a0304e95b995496ea3ac644c29371649b892b856e22f12a0bdeed
FUSET_URL=https://github.com/macos-fuse-t/fuse-t/releases/download/1.2.9/fuse-t-macos-installer-1.2.9.pkg
FUSET_SHA=a1b893740ded8ea034f1acc522ded1144f4a567a1f416daef8c1441cf2662f7f

PKGDIR="$(cd "$(dirname "$0")" && pwd)"
SRC="$(dirname "$PKGDIR")"
B="$PKGDIR/build"
PREFIX="$B/prefix"
ROOT="$B/root"
APP="$ROOT/Library/Application Support/kmtpfs"
export MACOSX_DEPLOYMENT_TARGET=$MINOS
CF="$ARCHS -mmacosx-version-min=$MINOS -O2"

pkg-config --exists fuse-t || { echo "FUSE-T not found (pkg-config fuse-t)"; exit 1; }
mkdir -p "$B/dl" "$B/src"

fetch() {   # url sha -> extracted source dir name on stdout
  f="$B/dl/$(basename "$1")"
  [ -f "$f" ] || curl -fL --retry 3 -o "$f" "$1" >&2
  echo "$2  $f" | shasum -a 256 -c - >&2
  d="$B/src/$(basename "$1" | sed 's/\.tar\..*//')"
  [ -d "$d" ] || tar -xf "$f" -C "$B/src"
  echo "$d"
}

if [ ! -f "$PREFIX/lib/libmtp.9.dylib" ]; then
  d=$(fetch "$LIBUSB_URL" "$LIBUSB_SHA")
  (cd "$d" && ./configure --prefix="$PREFIX" --disable-static --disable-dependency-tracking CFLAGS="$CF" LDFLAGS="$ARCHS" >/dev/null && make -j8 >/dev/null && make install >/dev/null)
  d=$(fetch "$LIBMTP_URL" "$LIBMTP_SHA")
  (cd "$d" && PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig" ./configure --prefix="$PREFIX" --disable-static --disable-dependency-tracking \
      --disable-mtpz --without-udev CFLAGS="$CF" LDFLAGS="$ARCHS" >/dev/null && make -j8 >/dev/null && make install >/dev/null)
fi

rm -rf "$ROOT"; mkdir -p "$APP/lib" "$APP/licenses" "$ROOT/Library/LaunchAgents"
cc $CF -Wall -Wextra -D_FILE_OFFSET_BITS=64 -I"$PREFIX/include" $(pkg-config --cflags fuse-t) $(PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig" pkg-config --cflags libusb-1.0) \
   -o "$APP/kmtpfs" "$SRC/kmtpfs.c" -L"$PREFIX/lib" -lmtp $(pkg-config --libs fuse-t) -framework CoreFoundation
cp "$PREFIX/lib/libmtp.9.dylib" "$PREFIX/lib/libusb-1.0.0.dylib" "$APP/lib/"
chmod 755 "$APP/lib/"*.dylib

# Point every load path at the bundled copies, then re-sign (arm64 kills binaries with a broken signature).
LIBMTP_OLD=$(otool -arch arm64 -L "$APP/kmtpfs" | awk '/libmtp/ {print $1}')
LIBUSB_OLD=$(otool -arch arm64 -L "$APP/lib/libmtp.9.dylib" | awk '/libusb/ {print $1}')
install_name_tool -change "$LIBMTP_OLD" @loader_path/lib/libmtp.9.dylib "$APP/kmtpfs"
install_name_tool -id @rpath/libmtp.9.dylib -change "$LIBUSB_OLD" @loader_path/libusb-1.0.0.dylib "$APP/lib/libmtp.9.dylib"
install_name_tool -id @rpath/libusb-1.0.0.dylib "$APP/lib/libusb-1.0.0.dylib"
for f in "$APP/lib/libusb-1.0.0.dylib" "$APP/lib/libmtp.9.dylib" "$APP/kmtpfs"; do codesign -f -s - "$f" 2>/dev/null; done
if otool -L "$APP/kmtpfs" "$APP/lib/"*.dylib | grep -v ':$' | grep -E "$B|/opt/homebrew"; then echo "build paths left in binaries"; exit 1; fi

install -m 755 "$SRC/kindle-mount.sh" "$APP/kindle-mount"
install -m 755 "$PKGDIR/uninstall.sh" "$APP/uninstall.sh"
install -m 644 "$PKGDIR/com.kmtpfs.mount.plist" "$ROOT/Library/LaunchAgents/com.kmtpfs.mount.plist"
cp "$SRC/LICENSE" "$APP/licenses/kmtpfs-LICENSE"
cp "$B/src/libusb-1.0.30/COPYING" "$APP/licenses/libusb-COPYING"
cp "$B/src/libmtp-1.1.23/COPYING" "$APP/licenses/libmtp-COPYING"
printf 'Bundled: libusb 1.0.30 (%s) and libmtp 1.1.23 (%s), unmodified, LGPL-2.1+.\nkmtpfs loads them from ../lib; you may replace them with your own builds.\nFUSE-T 1.2.9 (https://www.fuse-t.org/) is installed from its official notarized pkg if missing; licence in FUSE-T-LICENSE.txt.\n' \
  "$LIBUSB_URL" "$LIBMTP_URL" > "$APP/licenses/README.txt"
# FUSE-T: official pkg next to the install scripts, its licence with ours.
FT="$B/dl/$(basename "$FUSET_URL")"
[ -f "$FT" ] || curl -fL --retry 3 -o "$FT" "$FUSET_URL"
echo "$FUSET_SHA  $FT" | shasum -a 256 -c - >/dev/null
rm -rf "$B/scripts" "$B/ftx"; cp -R "$PKGDIR/scripts" "$B/scripts"; cp "$FT" "$B/scripts/fuse-t.pkg"
pkgutil --expand "$FT" "$B/ftx"
(cd "$B/ftx" && gunzip -dc fuse-t-core.pkg/Payload | cpio -id "./Library/Application Support/fuse-t/LICENSE.rtf" 2>/dev/null)
textutil -convert txt -output "$APP/licenses/FUSE-T-LICENSE.txt" "$B/ftx/Library/Application Support/fuse-t/LICENSE.rtf"
find "$ROOT" -name .DS_Store -delete
xattr -cr "$ROOT"   # extended attributes would become ._ files in the payload
export COPYFILE_DISABLE=1

pkgbuild --root "$ROOT" --scripts "$B/scripts" --identifier com.kmtpfs.pkg --version "$VERSION" \
  --install-location / "$B/kmtpfs-component.pkg" >/dev/null
productbuild --distribution "$PKGDIR/distribution.xml" --package-path "$B" --resources "$PKGDIR/resources" \
  "$PKGDIR/Kindle-Mount-$VERSION.pkg" >/dev/null
echo "built $PKGDIR/Kindle-Mount-$VERSION.pkg (unsigned)"
