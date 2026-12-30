#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
ulimit -c 0
flags=(-parse-as-library -enable-bare-slash-regex -swift-version 5 -target "$(uname -m)-apple-macosx14.0")
flags+=(-D HUB_TEST -D WITH_APP -D WITH_INPUTS -D WITH_CONNECTORS -D WITH_HOOK)
xcrun swiftc "${flags[@]}" Sources/*/*.swift Tests/*.swift -o .build/HubTests
/usr/bin/codesign --sign - --force --timestamp=none .build/HubTests
exec .build/HubTests

