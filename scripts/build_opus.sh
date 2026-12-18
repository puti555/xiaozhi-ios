#!/bin/bash
# 编译 libopus 静态库（device arm64 + simulator），供小智叨叨链接。
# 用静态库而不是 xcframework：未签名包由全能签重签，尽量不往包里放动态库，
# 少一个 Frameworks 就少一处可能签不好导致闪退的地方。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VER="1.4"
SRC="/tmp/opus-src-$VER"
OUT="$ROOT/vendor"
mkdir -p "$OUT"

if [ -f "$OUT/libopus-ios.a" ] && [ -f "$OUT/libopus-sim.a" ] && [ -f "$OUT/opus-include/opus/opus.h" ]; then
  echo "libopus 已就绪，跳过编译"
  exit 0
fi

if [ ! -d "$SRC" ]; then
  echo "==> 下载 opus $VER 源码"
  git clone --depth 1 --branch "v$VER" https://github.com/xiph/opus.git "$SRC"
fi

build_arch() {
  local sysroot="$1" archs="$2" out="$3" tag="$4"
  local bdir="/tmp/opus-build-$tag"
  rm -rf "$bdir"
  echo "==> 编译 opus（${tag} / ${archs}）"
  cmake -S "$SRC" -B "$bdir" \
    -DCMAKE_SYSTEM_NAME=iOS \
    -DCMAKE_OSX_SYSROOT="$sysroot" \
    -DCMAKE_OSX_ARCHITECTURES="$archs" \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=16.0 \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_SHARED_LIBS=OFF \
    -DOPUS_BUILD_PROGRAMS=OFF \
    -DOPUS_BUILD_TESTING=OFF \
    -DOPUS_FLOAT_FAST_DIV=OFF \
    >/dev/null
  cmake --build "$bdir" --config Release -j"$(sysctl -n hw.ncpu)" >/dev/null
  cp "$bdir/libopus.a" "$out"
  ls -lh "$out"
}

if [ ! -f "$OUT/libopus-ios.a" ]; then
  build_arch iphoneos arm64 "$OUT/libopus-ios.a" dev
fi
if [ ! -f "$OUT/libopus-sim.a" ]; then
  build_arch iphonesimulator "arm64;x86_64" "$OUT/libopus-sim.a" sim
fi

mkdir -p "$OUT/opus-include/opus"
cp "$SRC/include/"*.h "$OUT/opus-include/opus/"
echo "==> 头文件就位：$OUT/opus-include/opus"