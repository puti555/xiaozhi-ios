#!/bin/bash
# 小智叨叨 iOS —— Mac 上编译未签名 IPA。
# 在租来的 Mac mini 上运行：bash scripts/build_ipa.sh
# 产物：build/XzDaoDao-unsigned.ipa（未签名，用户用全能签 / Sideloadly 自签）。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

SCHEME="XzDaoDao"
ARCHIVE="build/${SCHEME}.xcarchive"
APP=""   # Archive 里的 .app 名字随 PRODUCT_NAME（这里是中文），稍后动态找
IPA="build/XzDaoDao-unsigned.ipa"

echo "==> 1/5 检查工具链"
if ! command -v xcodegen >/dev/null 2>&1; then
  echo "未找到 xcodegen，尝试 brew 安装…"
  brew install xcodegen || { echo "请先手动安装 xcodegen：brew install xcodegen"; exit 1; }
fi
xcodegen --version

echo "==> 2/5 生成 Xcode 工程"
xcodegen generate

echo "==> 3/5 解析 SPM 依赖（首版骨架无包，接 Opus 后在此解析）"
xcodebuild -resolvePackageDependencies -scheme "$SCHEME" || true

echo "==> 4/5 编译未签名 Archive"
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
  echo "Archive 产物缺失：$APP"; exit 1
fi

echo "==> 5/5 打包未签名 IPA"
rm -rf build/Payload
mkdir -p build/Payload
cp -R "$APP" build/Payload/
( cd build && zip -qr "XzDaoDao-unsigned.ipa" Payload )

echo "==> 完成"
ls -lh "$IPA"
shasum -a 256 "$IPA"
stat -f "fileSize: %z bytes" "$IPA"
