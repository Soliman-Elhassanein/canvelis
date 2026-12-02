#!/bin/sh
# Packages the Linux release bundle as a .deb: sh packaging/linux/build-deb.sh <version> <bundle-dir> <out-dir>
set -eu

version="$1"; bundle="$2"; out="$3"
here="$(cd "$(dirname "$0")" && pwd)"
root="$(mktemp -d)"
trap 'rm -rf "$root"' EXIT

mkdir -p "$root/DEBIAN" "$root/opt/canvelis" "$root/usr/bin" "$root/usr/share/applications" \
  "$root/usr/share/icons/hicolor/512x512/apps"
cp -r "$bundle"/. "$root/opt/canvelis/"
ln -s /opt/canvelis/canvelis "$root/usr/bin/canvelis"
cp "$here/canvelis.desktop" "$root/usr/share/applications/canvelis.desktop"
cp "$here/../../app/web/icons/Icon-512.png" "$root/usr/share/icons/hicolor/512x512/apps/canvelis.png"
cat > "$root/DEBIAN/control" <<CONTROL
Package: canvelis
Version: $version
Section: graphics
Priority: optional
Architecture: amd64
Depends: libgtk-3-0t64 | libgtk-3-0
Maintainer: Canvelis <https://github.com/Soliman-Elhassanein/canvelis>
Homepage: https://github.com/Soliman-Elhassanein/canvelis
Description: Handwriting and drawing on a canvas you can zoom into forever
CONTROL
mkdir -p "$out"
dpkg-deb --build --root-owner-group "$root" "$out/canvelis-$version-linux-amd64.deb"
