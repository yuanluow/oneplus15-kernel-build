#!/usr/bin/env bash
# =============================================================================
# OnePlus 15 (SM8850) GKI 内核 本地编译(WSL 和任何 x86_64 Linux 通用)
#
# 只是给 scripts/build.sh 设好本地用的目录,编译逻辑和云端 GitHub Actions 是同一份。
# 依赖安装、各发行版包名见 README。
#
# 用法:
#   ./scripts/wsl-build.sh                                  # 只出 AnyKernel3 zip 和 Image
#   KERNEL_RELEASE='6.12.58-android16-6-g925a103d123c-ab15898589-4k' \
#   BUILD_TIMESTAMP='Mon Jul 20 17:37:05 UTC 2026' \
#   STOCK_BOOT=~/boot_stock.img \
#   ./scripts/wsl-build.sh                                  # 伪装原厂版本号并打进原厂 boot.img
#
# 常用环境变量: STOCK_BOOT KERNEL_RELEASE BUILD_TIMESTAMP SRC_OWNER KSU_REF SUSFS_REF
#   NOMOUNT_REF BBG_REF JOBS BLOCK_MODULES AUTOFDO USE_CCACHE FGETPRIORITY UIDFAKE_KO
#   UIDFAKE_KO=hma_uidfake.ko 的路径(模块 zip 里 ko/android16-6.12_arm64_hma_uidfake.ko):
#   编完检查这个模块能不能在新内核上加载。
#
# 产物在 dist/。重复跑会复用 work/ 里的源码和 work/_cache 里的工具链、ccache;
# 全新来就删掉 work/。
# =============================================================================
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

case "$REPO_DIR" in /mnt/*)
  echo "请把仓库放到 WSL 的 Linux 目录(如 ~/op15),不要放在 /mnt/c 下:软链接和权限会出问题,也慢很多。"
  exit 1 ;;
esac
# 工具链是 x86_64 预编译版:x86_64 主机直接跑;arm64 主机(如 Apple Silicon 上的 OrbStack)
# 要有 Rosetta 或 qemu-user 帮它跑 x86_64 程序,还要装好 amd64 的 libc(见 README)
if [ "$(uname -m)" != x86_64 ]; then
  x86_ok=0
  for f in /proc/sys/fs/binfmt_misc/rosetta /proc/sys/fs/binfmt_misc/qemu-x86_64; do
    [ "$(head -n1 "$f" 2>/dev/null)" = enabled ] && x86_ok=1
  done
  [ $x86_ok = 1 ] || { echo "工具链是 x86_64 预编译版:$(uname -m) 主机需要 Rosetta 或 qemu-user 运行 x86_64 程序。"; exit 1; }
  [ -e /lib64/ld-linux-x86-64.so.2 ] || { echo "缺 amd64 的 libc:sudo dpkg --add-architecture amd64 后装 libc6:amd64 libstdc++6:amd64 zlib1g:amd64(见 README)"; exit 1; }
  # 主机工具用 x86_64 的 clang 编,目标也是 x86_64:要 amd64 的头文件和开发库
  for f in /usr/include/x86_64-linux-gnu/sys/types.h /usr/include/x86_64-linux-gnu/openssl/opensslconf.h \
           /usr/lib/x86_64-linux-gnu/libelf.so /usr/lib/x86_64-linux-gnu/libdw.so; do
    [ -e "$f" ] || { echo "缺 amd64 开发包($f):装 libc6-dev:amd64 libgcc-13-dev:amd64 libssl-dev:amd64 libelf-dev:amd64 libdw-dev:amd64 zlib1g-dev:amd64 libzstd-dev:amd64(见 README)"; exit 1; }
  done
fi

export WORK="${WORK:-$REPO_DIR/work/scheme-A}"   # 沿用以前的目录,已有源码可以直接复用
export CACHE="${CACHE:-$REPO_DIR/work/_cache}"
export TC_DIR="${TC_DIR:-$CACHE}"
export CCACHE_DIR="${CCACHE_DIR:-$CACHE/ccache}"
export CCACHE_MAXSIZE="${CCACHE_MAXSIZE:-10G}"

exec bash "$REPO_DIR/scripts/build.sh" "$@"
