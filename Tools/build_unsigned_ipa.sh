#!/usr/bin/env bash
# 在 macOS 上构建未签名 .ipa（本地与 CI 共用一套参数）。
# 用法： bash Tools/build_unsigned_ipa.sh [Release|Debug]
set -euo pipefail

CONFIG="${1:-Release}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

echo "== 重新生成工程 =="
/usr/bin/python3 Tools/generate_project.py

echo "== 编译（$CONFIG，arm64，不签名）=="
xcodebuild \
  -project ZYNPG_JH.xcodeproj \
  -scheme ZYNPG_JH \
  -configuration "$CONFIG" \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  CODE_SIGN_ENTITLEMENTS="" \
  DEVELOPMENT_TEAM="" \
  ONLY_ACTIVE_ARCH=NO \
  ARCHS=arm64 \
  build

APP="build/Build/Products/${CONFIG}-iphoneos/ZYNPG_JH.app"
[ -d "$APP" ] || { echo "找不到产物：$APP"; exit 1; }

echo "== 打包 ipa =="
rm -rf Payload out
mkdir -p Payload out
cp -R "$APP" Payload/
/usr/libexec/PlistBuddy -c 'Print :MinimumOSVersion' Payload/ZYNPG_JH.app/Info.plist || true
/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' Payload/ZYNPG_JH.app/Info.plist || true
(cd Payload && zip -qry "../out/ZYNPG_JH-unsigned.ipa" ZYNPG_JH.app)
rm -rf Payload

ls -lh out/ZYNPG_JH-unsigned.ipa
echo "完成：out/ZYNPG_JH-unsigned.ipa（未签名，需 TrollStore / SideStore / AltStore 自签安装）"
