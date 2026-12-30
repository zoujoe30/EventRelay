#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
stage="$(mktemp -d "$PWD/.build/stage.XXXXXX")"
app="$stage/MacEventHub.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Resources/Info.plist "$app/Contents/"
/usr/bin/plutil -lint "$app/Contents/Info.plist"
xcrun swift Scripts/Icon.swift "$stage/AppIcon.iconset"
/usr/bin/iconutil --convert icns "$stage/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"
arch="$(uname -m)"
flags=(-swift-version 5 -parse-as-library -enable-bare-slash-regex -target "$arch-apple-macosx14.0" -module-name MacEventHub)
identity="${CODE_SIGN_IDENTITY:--}"
case "${1:-debug}" in
  private)
    if [ "$#" != 3 ] || [ "$identity" = "-" ]; then
      echo "需提供本机签名身份、独立摘要配置和经核实的传输程序。" >&2
      exit 2
    fi
    flags+=(-D PERSONAL_FRIDAY -O -whole-module-optimization)
    /usr/bin/python3 -IBS Scripts/embed-friday.py "$app" "$2" "$3"
    ;;
  release) flags+=(-O -whole-module-optimization) ;;
  debug) ;;
  *) echo "Usage: build.sh [debug|release|private PROFILE TRANSPORT]" >&2; exit 2 ;;
esac
xcrun swiftc "${flags[@]}" Sources/*/*.swift -o "$app/Contents/MacOS/MacEventHub"
if [ "${1:-debug}" = "private" ]; then
  /usr/bin/codesign -f --sign "$identity" --timestamp=none --options runtime "$app"
elif [ "$identity" = "-" ]; then
  /usr/bin/codesign -f --sign - --timestamp=none --options runtime "$app"
else
  /usr/bin/codesign -f --sign "$identity" --timestamp --options runtime "$app"
fi
/usr/bin/codesign --verify --deep --strict "$app"
dest="$PWD/.build/MacEventHub.app"
if [ -e "$dest" ]; then
  id="$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$dest/Contents/Info.plist")"
  [ "$id" = "app.maceventhub.desktop" ] || { echo "Unexpected bundle in .build" >&2;exit 1; }
  mv "$dest" "$stage/previous.app"
fi
mv "$app" "$dest"
printf '%s\n' "$dest"

