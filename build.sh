#!/bin/bash
# 交叉编译 fly_LicheeRV（GC4653 80FPS 取流 + 绿色目标检测）
#
# 全部输入输出都在仓库目录内，WSL 只借用工具链与 SDK，不保存任何文件。
# 用法（Windows）：
#   wsl -e bash /mnt/d/study/LicheeRV/licheeRV-nano-greenTarget/build.sh
#
# 可用环境变量覆盖：
#   COMPILER      交叉工具链 bin 目录
#   CVI_SDK_ROOT  平台 SDK 根目录
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD="$REPO/build"
WORK="$(cd "$REPO/.." && pwd)"   # 仓库上一级：env/、LicheeRV-Nano-GC4653/ 都在这一层

# 默认工具链与 SDK 位置（可用环境变量覆盖）：
#   1) <仓库上一级>/env/toolchain/...  + <仓库上一级>/env/sipeed-sdk-build（旧电脑的完整环境）
#   2) 没有就退到 LicheeRV-Nano-GC4653/speed-fry/workspace 下的 build-only 子集
#      （工具链在 LicheeRV-Nano-Build/host-tools，SDK 布局用 env/setup-sdk-from-speedfry.sh 拼出）
# CVI_SDK_ROOT 指向 SDK 产物目录（include/ lib/ lib_dyn/ kernel_include/），
# 不是源码树 env/sipeed-sdk —— 见 docs/HANDOFF_WSL_BUILD_ENV.md 的已知问题记录。
SPEEDFRY_TC="$WORK/LicheeRV-Nano-GC4653/speed-fry/workspace/LicheeRV-Nano-Build/host-tools/gcc/riscv64-linux-musl-x86_64/bin"
if [ -z "${COMPILER:-}" ]; then
  if [ -x "$WORK/env/toolchain/host-tools/gcc/riscv64-linux-musl-x86_64/bin/riscv64-unknown-linux-musl-gcc" ]; then
    COMPILER="$WORK/env/toolchain/host-tools/gcc/riscv64-linux-musl-x86_64/bin"
  else
    COMPILER="$SPEEDFRY_TC"
  fi
fi
if [ -z "${CVI_SDK_ROOT:-}" ]; then
  CVI_SDK_ROOT="$WORK/env/sipeed-sdk-build"
fi
export COMPILER CVI_SDK_ROOT

echo "=== 环境 ==="
echo "COMPILER     = $COMPILER"
echo "CVI_SDK_ROOT = $CVI_SDK_ROOT"
[ -x "$COMPILER/riscv64-unknown-linux-musl-gcc" ] || { echo "缺少交叉工具链：$COMPILER（可用 COMPILER=... 指定）"; exit 1; }
[ -d "$CVI_SDK_ROOT/include" ] || { echo "缺少平台 SDK：$CVI_SDK_ROOT/include（可用 CVI_SDK_ROOT=... 指定）"; exit 1; }
"$COMPILER/riscv64-unknown-linux-musl-gcc" --version | head -1

echo "=== 配置 ==="
rm -rf "$BUILD"
cmake -S "$REPO" -B "$BUILD" -DCMAKE_BUILD_TYPE=Release > /tmp/fly_cmake.log 2>&1 || {
  echo "CMake 配置失败："; tail -20 /tmp/fly_cmake.log; exit 1; }

echo "=== 编译 ==="
cmake --build "$BUILD" -j"$(nproc)" 2>&1 | tail -6

echo "=== 产物 ==="
ls -l "$BUILD/bin/camera"
file "$BUILD/bin/camera"
echo BUILD_OK