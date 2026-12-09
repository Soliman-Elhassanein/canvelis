#!/bin/sh
# Wraps the Linux release bundle in Canvelis-x86_64.AppImage.
# Usage: sh packaging/linux/appimage/build-appimage.sh <bundle-dir> <out-dir>
set -eu

bundle="$1"
out="$2"
here="$(cd "$(dirname "$0")" && pwd)"
tool_version=1.9.1
tool_sha256=ed4ce84f0d9caff66f50bcca6ff6f35aae54ce8135408b3fa33abfc3cb384eb0

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

tool="${APPIMAGETOOL:-$work/appimagetool}"
if [ ! -x "$tool" ]; then
  curl -fsSL -o "$tool" \
    "https://github.com/AppImage/appimagetool/releases/download/$tool_version/appimagetool-x86_64.AppImage"
  echo "$tool_sha256  $tool" | sha256sum -c -
  chmod +x "$tool"
fi

appdir="$work/Canvelis.AppDir"
mkdir -p "$appdir"
cp -r "$bundle"/. "$appdir/"
cp "$here/AppRun" "$appdir/AppRun"
cp "$here/../canvelis.desktop" "$appdir/canvelis.desktop"
cp "$here/../icons/hicolor/256x256/apps/canvelis.png" "$appdir/canvelis.png"
ln -s canvelis.png "$appdir/.DirIcon"

mkdir -p "$out"
# GitHub runners have no FUSE, so the tool runs from its extracted copy.
ARCH=x86_64 APPIMAGE_EXTRACT_AND_RUN=1 "$tool" --no-appstream "$appdir" "$out/Canvelis-x86_64.AppImage"
echo "Built $out/Canvelis-x86_64.AppImage"
