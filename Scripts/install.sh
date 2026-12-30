#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
target="$HOME/Applications/MacEventHub.app"
if [ -e "$target" ] || [ -L "$target" ] || [ -e "/Applications/MacEventHub.app" ]; then
  echo "已有安装，未覆盖。请退出应用并保留旧版后再安装。" >&2
  exit 1
fi
./Scripts/build.sh release
mkdir -p "$HOME/Applications"
/usr/bin/ditto .build/MacEventHub.app "$target"
/usr/bin/codesign --verify --deep --strict "$target"
echo "已安装到 $target"
/usr/bin/open "$target"
