#!/bin/sh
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
secret="$(ldd "$appdir/lib/libflutter_secure_storage_linux_plugin.so" | sed -n 's/.*libsecret-1.so.0 => \([^ ]*\).*/\1/p')"
cp -L "$secret" "$appdir/lib/libsecret-1.so.0"
cp "$here/AppRun" "$appdir/AppRun"
cp "$here/../canvelis.desktop" "$appdir/canvelis.desktop"
cp "$here/../icons/hicolor/256x256/apps/canvelis.png" "$appdir/canvelis.png"
ln -s canvelis.png "$appdir/.DirIcon"

mkdir -p "$out"
ARCH=x86_64 APPIMAGE_EXTRACT_AND_RUN=1 "$tool" --no-appstream "$appdir" "$out/Canvelis-x86_64.AppImage"
echo "Built $out/Canvelis-x86_64.AppImage"
