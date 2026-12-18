#!/bin/sh
# Builds Kindle-Mount-<version>.pkg: kmtpfs + kindle-mount watcher + LaunchAgent for all users.
# libusb and libmtp are built from their release tarballs as universal (arm64 + x86_64) dylibs for macOS 15+
# (FUSE-T's own floor) and shipped inside the pkg. FUSE-T is NOT bundled (its licence): the installer
# refuses to run until it is installed.
# Needs: Xcode Command Line Tools, pkg-config, FUSE-T. Usage: pkg/build-pkg.sh   (output in pkg/)
set -eu
VERSION=0.1.0
MINOS=15.0
ARCHS="-arch arm64 -arch x86_64"
LIBUSB_URL=https://github.com/libusb/libusb/releases/download/v1.0.30/libusb-1.0.30.tar.bz2
LIBUSB_SHA=fea36f34f9156400209595e300840767ab1a385ede1dc7ee893015aea9c6dbaf
LIBMTP_URL=https://downloads.sourceforge.net/project/libmtp/libmtp/1.1.23/libmtp-1.1.23.tar.gz
LIBMTP_SHA=74a2b6e8cb4a0304e95b995496ea3ac644c29371649b892b856e22f12a0bdeed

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
   -o "$APP/kmtpfs" "$SRC/kmtpfs.c" -L"$PREFIX/lib" -lmtp $(pkg-config --libs fuse-t)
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
printf 'Bundled: libusb 1.0.30 (%s) and libmtp 1.1.23 (%s), unmodified, LGPL-2.1+.\nkmtpfs loads them from ../lib; you may replace them with your own builds.\nFUSE-T is not bundled: https://www.fuse-t.org/\n' \
  "$LIBUSB_URL" "$LIBMTP_URL" > "$APP/licenses/README.txt"
find "$ROOT" -name .DS_Store -delete
xattr -cr "$ROOT"   # extended attributes would become ._ files in the payload
export COPYFILE_DISABLE=1

pkgbuild --root "$ROOT" --scripts "$PKGDIR/scripts" --identifier com.kmtpfs.pkg --version "$VERSION" \
  --install-location / "$B/kmtpfs-component.pkg" >/dev/null
productbuild --distribution "$PKGDIR/distribution.xml" --package-path "$B" --resources "$PKGDIR/resources" \
  "$PKGDIR/Kindle-Mount-$VERSION.pkg" >/dev/null
echo "built $PKGDIR/Kindle-Mount-$VERSION.pkg (unsigned)"
