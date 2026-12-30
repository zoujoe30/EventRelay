#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if ! /usr/bin/xcode-select -p >/dev/null 2>&1 || ! /usr/bin/xcrun --find swiftc >/dev/null 2>&1; then
  echo "从源码安装需要 Apple Command Line Tools。请先在终端运行 xcode-select --install，再重新打开本文件。" >&2
  exit 1
fi
echo "即将在本机从源码构建 Mac 事件中心。安装后不会自动启用模型、登录启动或 Webhook。"
exec ./Scripts/install.sh

