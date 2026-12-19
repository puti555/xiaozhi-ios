#!/bin/bash
# 小智 iOS —— 编译未签名 IPA。
# 产物：build/XiaoZhi-unsigned.ipa（未签名，用全能签 / Sideloadly 自签）
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

SCHEME="XiaoZhi"
ARCHIVE="build/${SCHEME}.xcarchive"
IPA="build/XiaoZhi-unsigned.ipa"

echo "==> 1/6 检查工具链"
if ! command -v xcodegen >/dev/null 2>&1; then
  echo "未找到 xcodegen，尝试 brew 安装…"
  brew install xcodegen
fi
xcodegen --version

echo "==> 2/6 编译 libopus 静态库"
bash scripts/build_opus.sh

echo "==> 3/6 生成 Xcode 工程"
xcodegen generate

echo "==> 4/6 编译未签名 Archive"
rm -rf build
xcodebuild archive \
  -scheme "$SCHEME" \
  -configuration Release \
  -archivePath "$ARCHIVE" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGN_IDENTITY="" \
  PROVISIONING_PROFILE_SPECIFIER="" \
  SWIFT_COMPILATION_MODE=wholemodule \
  ENABLE_BITCODE=NO

APP=$(find "$ARCHIVE/Products/Applications" -maxdepth 1 -name "*.app" -print -quit)
if [ -z "$APP" ] || [ ! -d "$APP" ]; then
  echo "Archive 产物缺失"; exit 1
fi

echo "==> 5/6 打包未签名 IPA"
rm -rf build/Payload
mkdir -p build/Payload
cp -R "$APP" build/Payload/
( cd build && zip -qr "XiaoZhi-unsigned.ipa" Payload )

echo "==> 6/6 完成"
ls -lh "$IPA"
shasum -a 256 "$IPA"
