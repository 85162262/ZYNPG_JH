#!/usr/bin/env bash
# Build the hongguo-tv Go core into Frameworks/HongguoCore.a.
#
# Must run on macOS (needs Xcode command line tools + Go 1.25+).
# Usage:
#   HONGGUO_REPO=~/hongguo-tv Tools/build_hongguo_core.sh
#   python3 Tools/generate_project.py   # 让 -force_load 写进 build settings
#
# 没有这个 .a 时 App 仍可编译运行，应用市场右上角会显示
# “红果核心未安装：Frameworks/HongguoCore.a 未链接”。
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO="${HONGGUO_REPO:-$HOME/hongguo-tv}"
OUT_DIR="$ROOT_DIR/Frameworks"

if [ ! -f "$REPO/scripts/build_ios_core.sh" ]; then
  echo "找不到 hongguo-tv 仓库：$REPO" >&2
  echo "用 HONGGUO_REPO=/path/to/hongguo-tv 指定路径后重试。" >&2
  exit 1
fi

# GUI / 非登录 shell 下 PATH 里常常没有 go，这里补几个常见安装位置。
if ! command -v go >/dev/null 2>&1; then
  for candidate in /usr/local/go/bin /opt/homebrew/bin "$HOME/go/bin" "$HOME/sdk/go/bin"; do
    if [ -x "$candidate/go" ]; then
      export PATH="$candidate:$PATH"
      break
    fi
  done
fi
if ! command -v go >/dev/null 2>&1; then
  echo "找不到 Go（需要 1.25+）：brew install go 后重试，或把 go 加进 PATH。" >&2
  exit 1
fi
echo "==> $(go version)"

if ! xcrun --find clang >/dev/null 2>&1; then
  echo "找不到 Xcode 命令行工具：xcode-select --install 后重试。" >&2
  exit 1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "==> 编译 Go 核心（device + simulator）"
"$REPO/scripts/build_ios_core.sh" "$TMP_DIR"

mkdir -p "$OUT_DIR"
cp "$TMP_DIR/HongguoCore.a" "$OUT_DIR/HongguoCore.a"
cp "$TMP_DIR/HongguoCore.h" "$OUT_DIR/HongguoCore.h"

echo "==> 已写入 $OUT_DIR/HongguoCore.a"
lipo -info "$OUT_DIR/HongguoCore.a" || true
echo
echo "下一步：python3 Tools/generate_project.py（写入 -Wl,-force_load）"
