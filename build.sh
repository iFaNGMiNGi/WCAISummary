#!/bin/bash
# 编译 WCAISummary.dylib
# 工具链/SDK 默认复用同级 ../WCFavGroups 下的 toolchain 与 sdks，
# 也可用环境变量指定自己的：WCAI_SDK（iPhoneOS SDK 路径，必填其一）、
# WCAI_TOOLCHAIN（自带 clang/lld 的目录）、WCAI_LLD（ld64.lld 路径）。
# 没有自带工具链时自动回退系统 clang + 系统 ld64.lld（任意 llvm 版本）。
set -e
cd "$(dirname "$0")"
./check.sh
TC="${WCAI_TOOLCHAIN:-$PWD/../WCFavGroups/toolchain}"
SDK="${WCAI_SDK:-$PWD/../WCFavGroups/sdks/iPhoneOS16.5.sdk}"
if [ ! -d "$SDK" ]; then
  echo "找不到 iPhoneOS SDK：$SDK" >&2
  echo "请下载 iPhoneOS SDK（14.0 以上均可，如 theos/sdks 的 iPhoneOS16.5.sdk），" >&2
  echo "然后这样编译：WCAI_SDK=/path/to/iPhoneOS16.5.sdk ./build.sh" >&2
  exit 1
fi
# SDK 版本从目录名推导（iPhoneOS16.5.sdk → 16.5），推导不出用 16.5
SDK_VER="$(basename "$SDK" | sed -n 's/^iPhoneOS\([0-9][0-9.]*\)\.sdk$/\1/p')"
SDK_VER="${SDK_VER:-16.5}"
if [ -x "$TC/bin/clang" ]; then
  export LD_LIBRARY_PATH="$TC/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  CLANG="$TC/bin/clang"; LLD="${WCAI_LLD:-$TC/bin/ld64.lld}"
else
  CLANG="$(command -v clang || true)"
  LLD="${WCAI_LLD:-$(command -v ld64.lld || true)}"
  if [ -z "$LLD" ]; then
    for cand in /usr/lib/llvm-*/bin/ld64.lld /usr/local/bin/ld64.lld; do
      [ -x "$cand" ] && LLD="$cand" && break
    done
  fi
  if [ -z "$CLANG" ] || [ -z "$LLD" ]; then
    echo "找不到系统 clang 或 ld64.lld（clang=$CLANG lld=$LLD）" >&2
    echo "请安装 clang/lld，或用 WCAI_TOOLCHAIN / WCAI_LLD 指定路径。" >&2
    exit 1
  fi
fi
"$CLANG" -target arm64-apple-ios14.0 -isysroot "$SDK" \
  -fobjc-arc -fblocks -O2 -dynamiclib WCAISummary.m -o WCAISummary.dylib \
  -framework UIKit -framework Foundation -framework CoreGraphics -framework QuartzCore \
  -install_name @rpath/WCAISummary.dylib \
  -fuse-ld="$LLD" -Wl,-platform_version,ios,14.0,"$SDK_VER" -Wl,-arch,arm64 -Wl,-adhoc_codesign
echo "OK: $(file WCAISummary.dylib)"
