#!/usr/bin/env bash
# OnePlus 15 (SM8850) GKI kernel: 6.12.58 + KernelSU + SUSFS + NoMount (built in) + BBG + TTL + IP_SET + BBR default
#
# The one build script, used by GitHub Actions and (through scripts/wsl-build.sh) by local builds.
# Re-running it on an existing work dir is safe: every step skips what is already done.
set -euo pipefail

: "${SRC_OWNER:=OnePlusOSS}"
: "${KSU_REF:=release}"   # release = newest KernelSU tag (matches the newest manager), or a branch/tag/commit
: "${SUSFS_REF:=gki-android16-6.12}"
: "${BBG_REF:=}"
: "${NOMOUNT_REF:=}"
: "${KERNEL_RELEASE:=}"
: "${BUILD_TIMESTAMP:=}"
: "${STOCK_BOOT:=}"        # stock boot.img: needed for boot.img and the CRC check
: "${FGETPRIORITY:=1}"     # 1 = build in fgetpriority v0.0.4 (UID hiding for getpriority/ioprio)
: "${UIDFAKE_KO:=}"        # optional hma_uidfake.ko (android16-6.12) to check against the new kernel
: "${USE_CCACHE:=auto}"    # auto = use ccache when it is installed, 0 = never
: "${AUTOFDO:=1}"          # 1 = compile with the stock AutoFDO profile (what Kleaf does for GKI)
: "${JOBS:=$(nproc --all)}"
BLOCK_MODULES="${BLOCK_MODULES-oplus_secure_guard_new}"

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
: "${WORK:=$REPO_DIR/work}"
: "${CACHE:=$WORK/_cache}"  # downloads shared between runs: SUSFS, AnyKernel3, magiskboot
: "${TC_DIR:=$CACHE}"       # toolchains (CI restores them from the Actions cache)
DIST="${DIST:-$REPO_DIR/dist}"
SRC_BRANCH="oneplus/sm8850_b_16.0.0_oneplus_15"
MANIFEST_URL="https://raw.githubusercontent.com/OnePlusOSS/kernel_manifest/oneplus/sm8850/oneplus_15.xml"
CLO="https://git.codelinaro.org/clo/la"
SCHEME=A                    # only scheme A is built; kept in file names for older releases

# Baseband-guard's setup.sh uses gawk-only awk (3-argument match()); Debian/Ubuntu default to mawk
grep -q 'GNU Awk' <<<"$(awk --version 2>/dev/null)" || { echo "ERROR: awk is not GNU awk: install gawk (sudo apt-get install gawk)"; exit 1; }

mkdir -p "$WORK" "$CACHE" "$TC_DIR" "$DIST"
cd "$WORK"

if [ -n "${GITHUB_ACTIONS:-}" ]; then
  group() { echo "::group::$*"; }; endgroup() { echo "::endgroup::"; }
  warn() { echo "::warning::$*"; }; err() { echo "::error::$*"; }
else
  group() { echo; echo "========== $* =========="; }; endgroup() { :; }
  warn() { echo "WARNING: $*"; }; err() { echo "ERROR: $*"; }
fi
die() { err "$*"; exit 1; }
retry() { local n=0; until "$@"; do n=$((n+1)); [ $n -ge 5 ] && return 1; echo "retry $n: $*"; sleep $((n*10)); done; }
# Patch helper: apply once, recognise an already applied patch, fail loudly otherwise.
apply_once() { # dir patchfile what
  if (cd "$1" && patch -p1 -R --dry-run -s -f < "$2" >/dev/null 2>&1); then
    echo "$3: already applied"
  else
    (cd "$1" && patch -p1 --forward --no-backup-if-mismatch < "$2") || die "$3 did not apply"
  fi
}

# ---------------------------------------------------------------- source
group "Kernel source"
if [ ! -d common/.git ]; then
  rm -rf common
  if ! retry git clone --depth=1 -b "$SRC_BRANCH" "https://github.com/$SRC_OWNER/android_kernel_common_oneplus_sm8850.git" common; then
    warn "Fork under $SRC_OWNER not found, falling back to OnePlusOSS"
    rm -rf common
    retry git clone --depth=1 -b "$SRC_BRANCH" https://github.com/OnePlusOSS/android_kernel_common_oneplus_sm8850.git common
  fi
else
  echo "work/common exists, reusing it (delete $WORK to start over)"
fi
# The build commits its changes on top of the source commit; the source is the first commit.
SRC_REV="$(git -C common rev-list --max-parents=0 HEAD | tail -n1)"
SRC_COMMIT="$(git -C common rev-parse "$SRC_REV")"
SRC_SUBJECT="$(git -C common log -1 --format=%s "$SRC_REV")"
SRC_EPOCH="$(git -C common log -1 --format=%ct "$SRC_REV")"
KVER="$(make -s -C common kernelversion)"
echo "Source: $SRC_COMMIT  $SRC_SUBJECT"
echo "Kernel version: $KVER"
[ "$KVER" = "6.12.58" ] || warn "Expected 6.12.58, got $KVER"
. common/build.config.constants   # CLANG_VERSION, RUSTC_VERSION
echo "CLANG_VERSION=$CLANG_VERSION RUSTC_VERSION=$RUSTC_VERSION"
endgroup

# ---------------------------------------------------------------- toolchains (same revisions as OnePlus manifest)
group "Toolchains"
retry curl -fsSL --retry 3 "$MANIFEST_URL" -o "$CACHE/manifest.xml"
rev_of() { python3 -I - "$CACHE/manifest.xml" "$1" <<'PY'
import sys, xml.etree.ElementTree as ET
for p in ET.parse(sys.argv[1]).getroot().iter("project"):
    if p.get("name") == sys.argv[2]:
        print(p.get("revision")); break
PY
}
CLANG_REV="$(rev_of kernelplatform/prebuilts-master/clang/host/linux-x86)"
RUST_REV="$(rev_of kernel_platform/prebuilts/rust)"
TOOLS_REV="$(rev_of kernel_platform/prebuilts/clang-tools)"
echo "clang rev=$CLANG_REV rust rev=$RUST_REV clang-tools rev=$TOOLS_REV"
[ -n "$CLANG_REV" ] && [ -n "$RUST_REV" ] && [ -n "$TOOLS_REV" ] || die "could not read toolchain revisions from manifest"

fetch_subdir() { # project rev subdir dest
  local proj="$1" rev="$2" sub="$3" dest="$4" name
  name="$(basename "$proj")"
  # .rev marks a complete download of exactly this revision
  if [ "$(cat "$dest/.rev" 2>/dev/null)" = "$rev $sub" ]; then echo "cached: $dest ($sub)"; return 0; fi
  rm -rf "$dest"; mkdir -p "$dest"
  retry curl -fL --retry 3 -o "$dest.tar.gz" "$CLO/$proj/-/archive/$rev/$name-$rev.tar.gz?path=$sub"
  tar -xzf "$dest.tar.gz" -C "$dest"
  rm -f "$dest.tar.gz"
  echo "$rev $sub" > "$dest/.rev"
}
fetch_subdir kernelplatform/prebuilts-master/clang/host/linux-x86 "$CLANG_REV" "clang-$CLANG_VERSION" "$TC_DIR/tc-clang"
fetch_subdir kernel_platform/prebuilts/rust "$RUST_REV" "linux-x86/${RUSTC_VERSION%.p*}" "$TC_DIR/tc-rust"
fetch_subdir kernel_platform/prebuilts/clang-tools "$TOOLS_REV" "linux-x86/bin" "$TC_DIR/tc-tools"

CLANG_BIN="$(dirname "$(find "$TC_DIR/tc-clang" -path '*/bin/clang' | head -n1)")"
RUST_BIN="$(dirname "$(find "$TC_DIR/tc-rust" -path '*/bin/rustc' | head -n1)")"
BINDGEN_BIN="$(dirname "$(find "$TC_DIR/tc-tools" -path '*/bin/bindgen' | head -n1)")"
RUST_ROOT="$(dirname "$RUST_BIN")"
chmod +x "$BINDGEN_BIN/bindgen" || true
export PATH="$CLANG_BIN:$RUST_BIN:$BINDGEN_BIN:$PATH"
export LIBCLANG_PATH="$(dirname "$CLANG_BIN")/lib"
clang --version | head -n1
rustc --version
bindgen --version || warn "bindgen did not run"
endgroup

# ---------------------------------------------------------------- SUSFS
group "SUSFS ($SUSFS_REF)"
if [ -d "$CACHE/susfs/.git" ]; then
  git -C "$CACHE/susfs" fetch -q origin || warn "could not update the cached SUSFS clone"
else
  rm -rf "$CACHE/susfs"
  retry git clone --filter=blob:none https://gitlab.com/simonpunk/susfs4ksu.git "$CACHE/susfs"
fi
# a branch name means its newest commit on the remote, anything else is a commit/tag
git -C "$CACHE/susfs" checkout -q --detach "origin/$SUSFS_REF" 2>/dev/null || git -C "$CACHE/susfs" checkout -q --detach "$SUSFS_REF"
SUSFS_DESC="$(git -C "$CACHE/susfs" rev-parse --short HEAD), $(git -C "$CACHE/susfs" log -1 --format=%cs)"
echo "SUSFS: $SUSFS_DESC"
if grep -q 'CONFIG_KSU_SUSFS) += susfs.o' common/fs/Makefile 2>/dev/null; then
  echo "SUSFS kernel patch: already applied"
else
  cp -v "$CACHE"/susfs/kernel_patches/fs/* common/fs/
  cp -v "$CACHE"/susfs/kernel_patches/include/linux/* common/include/linux/
  # Upstream bug: with ENABLE_LOG off, susfs.c defines no SUSFS_LOGI_RL/SUSFS_LOGE_RL -> add empty ones
  if [ "$(grep -c 'define SUSFS_LOGI_RL' common/fs/susfs.c)" = 1 ]; then
    sed -i 's/^#define SUSFS_LOGE(fmt, \.\.\.)[[:space:]]*$/&\n#define SUSFS_LOGI_RL(fmt, ...)\n#define SUSFS_LOGE_RL(fmt, ...)/' common/fs/susfs.c
    [ "$(grep -c 'define SUSFS_LOGI_RL' common/fs/susfs.c)" = 2 ] || die "could not add empty SUSFS_LOG*_RL macros"
  fi
  (cd common && patch -p1 --forward --no-backup-if-mismatch < "$CACHE/susfs/kernel_patches/50_add_susfs_in_gki-android16-6.12.patch") || true
  REJ="$(cd common && find . -name '*.rej' | sort)"
  if [ "$REJ" = "./fs/proc/task_mmu.c.rej" ]; then
    # Known: OnePlus 6.12.58 task_mmu.c differs from upstream SUSFS target; port the SUS_MAP hunks
    warn "SUSFS task_mmu.c hunks rejected, applying OnePlus port (scripts/fix_task_mmu.py)"
    python3 -I "$REPO_DIR/scripts/fix_task_mmu.py" common/fs/proc/task_mmu.c
    rm -f common/fs/proc/task_mmu.c.rej
  elif [ -n "$REJ" ]; then
    err "SUSFS kernel patch did not apply cleanly. Rejected hunks:"
    (cd common && for f in $REJ; do echo "== $f"; cat "$f"; done)
    exit 1
  fi
fi
endgroup

# ---------------------------------------------------------------- KernelSU
if [ "$KSU_REF" = release ]; then
  KSU_REF="$(git ls-remote --tags --refs https://github.com/tiann/KernelSU.git 'v*' | sed 's|.*refs/tags/||' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n1)"
  [ -n "$KSU_REF" ] || die "could not find the newest KernelSU release tag"
fi
group "KernelSU ($KSU_REF)"
KSU_PATCH="$CACHE/susfs/kernel_patches/KernelSU/10_enable_susfs_for_ksu.patch"
# A reused work dir may hold another KernelSU version: start that part over when the ref changed
if [ -d common/KernelSU ] && [ "$(cat common/KernelSU/.op15-ksu-ref 2>/dev/null)" != "$KSU_REF $SUSFS_DESC" ]; then
  echo "KernelSU in work dir is not $KSU_REF with SUSFS $SUSFS_DESC, fetching it again"
  rm -rf common/KernelSU
fi
if [ ! -d common/KernelSU ]; then
  (cd common && curl -LSs "https://raw.githubusercontent.com/tiann/KernelSU/main/kernel/setup.sh" | bash -s "$KSU_REF")
fi
if grep -q 'KSU_SUSFS' common/KernelSU/kernel/Kconfig 2>/dev/null; then
  echo "SUSFS KernelSU patch: already applied"
elif (cd common/KernelSU && patch -p1 --forward --dry-run -s < "$KSU_PATCH" >/dev/null); then
  (cd common/KernelSU && patch -p1 --forward --no-backup-if-mismatch < "$KSU_PATCH")
else
  # Newer KernelSU than SUSFS was synced with. Known drift is ported by scripts/fix_ksu_susfs.py;
  # anything else falls back to the KernelSU commit SUSFS last synced with.
  (cd common/KernelSU && patch -p1 --forward --no-backup-if-mismatch < "$KSU_PATCH") || true
  REJ="$(cd common/KernelSU && find . -name '*.rej' | sort)"
  if [ "$REJ" = "./kernel/policy/allowlist.c.rej" ]; then
    warn "SUSFS KernelSU patch: allowlist.c hunk rejected on $KSU_REF, applying port (scripts/fix_ksu_susfs.py)"
    python3 -I "$REPO_DIR/scripts/fix_ksu_susfs.py" common/KernelSU
  else
    SYNC_REF="$(git -C "$CACHE/susfs" log -n 100 --format=%B | grep -oP 'tiann/KernelSU/commit/\K[0-9a-f]{40}' | head -n1 || true)"
    warn "SUSFS KernelSU patch does not apply on $KSU_REF (rejected: ${REJ:-none}), falling back to SUSFS sync point ${SYNC_REF:-<none>}"
    [ -n "$SYNC_REF" ] || die "no KernelSU sync point found in SUSFS history"
    git -C common/KernelSU reset -q --hard && git -C common/KernelSU clean -qfd
    git -C common/KernelSU checkout -q "$SYNC_REF"
    (cd common/KernelSU && patch -p1 --forward --no-backup-if-mismatch < "$KSU_PATCH") \
      || die "SUSFS KernelSU patch does not apply even on $SYNC_REF"
  fi
fi
KSU_VERSION_CODE=$((30000 + $(git -C common/KernelSU rev-list --count HEAD)))
echo "$KSU_REF $SUSFS_DESC" > common/KernelSU/.op15-ksu-ref
KSU_DESC="$(git -C common/KernelSU describe --tags --always) ($(git -C common/KernelSU rev-parse --short HEAD), $(git -C common/KernelSU log -1 --format=%cs)), version $KSU_VERSION_CODE"
echo "KernelSU: $KSU_DESC"
# On 6.10+ kbuild, $(src) already contains $(srctree) and srctree is ".." for O=out,
# so KernelSU's "$(srctree)/$(src)" include dir is wrong (uapi/app_profile.h not found).
# Pin it to the absolute in-tree path.
if ! grep -q 'KSU_KERNEL_DIR := $(abspath $(srctree))/drivers/kernelsu' common/KernelSU/kernel/Kbuild; then
  sed -i 's|^ccflags-y += -I$(KSU_KERNEL_DIR) -I$(KSU_KERNEL_DIR)/include|KSU_KERNEL_DIR := $(abspath $(srctree))/drivers/kernelsu\n&|' common/KernelSU/kernel/Kbuild
  grep -q 'KSU_KERNEL_DIR := $(abspath $(srctree))/drivers/kernelsu' common/KernelSU/kernel/Kbuild || die "could not fix KSU_KERNEL_DIR"
fi
endgroup

# ---------------------------------------------------------------- NoMount (built in)
group "NoMount (built-in)"
if [ ! -d common/NoMount ]; then
  (cd common && curl -LSs "https://raw.githubusercontent.com/maxsteeel/nomount/master/kernel/setup.sh" | bash -s ${NOMOUNT_REF:+"$NOMOUNT_REF"})
fi
NOMOUNT_DESC="$(git -C common/NoMount describe --tags --always) (built-in)"
echo "NoMount: $NOMOUNT_DESC"
endgroup

# ---------------------------------------------------------------- source patches
# unicode bypass fix: blocks the zero-width-character trick that lets apps see
# /sdcard/Android/data/<pkg> of hidden apps (Duck Detector "Android/data ZWC / Ignorable CodePoint Bypass").
# Vendor module block list (built-in sg_unblock): oplus_secure_guard_new never loads.
# fgetpriority v0.0.4 built in at the find_user() call sites (FGETPRIORITY=0 leaves them stock).
group "Source patches"
apply_once common "$REPO_DIR/patches/unicode_bypass_fix.patch" "unicode bypass fix"
python3 -I "$REPO_DIR/scripts/builtin_mods.py" common "$REPO_DIR" "$BLOCK_MODULES" "$FGETPRIORITY"
endgroup

# ---------------------------------------------------------------- Baseband-guard
group "Baseband-guard"
if [ ! -d common/Baseband-guard ]; then
  (cd common && curl -LSs "https://raw.githubusercontent.com/vc-teahouse/Baseband-guard/main/setup.sh" | bash -s ${BBG_REF:+"$BBG_REF"})
fi
BBG_DESC="$(git -C common/Baseband-guard rev-parse --short HEAD 2>/dev/null || echo "${BBG_REF:-main}")"
endgroup

# ---------------------------------------------------------------- config
group "Configure"
cd common
grep -q 'added by oneplus15-kernel-build' arch/arm64/configs/gki_defconfig \
  || cat "$REPO_DIR/configs/common.config" "$REPO_DIR/configs/scheme-A.config" >> arch/arm64/configs/gki_defconfig

MAKE_ARGS=(O=out ARCH=arm64 LLVM=1 LLVM_IAS=1
  RUSTC=rustc HOSTRUSTC=rustc BINDGEN=bindgen
  RUST_LIB_SRC="$RUST_ROOT/lib/rustlib/src/rust/library")

# Same flags as Google's Kleaf GKI build (common/BUILD.bazel kernel_aarch64):
# KCFLAGS from build.config.common and the AutoFDO profile shipped in the source.
KCFLAGS_EXTRA="-D__ANDROID_COMMON_KERNEL__"
AFDO_PROFILE="$PWD/gki/aarch64/afdo/kernel.afdo"
AFDO_DESC="off"
if [ "$AUTOFDO" = 1 ] && [ -s "$AFDO_PROFILE" ]; then
  MAKE_ARGS+=(CLANG_AUTOFDO_PROFILE="$AFDO_PROFILE")
  AFDO_DESC="gki/aarch64/afdo/kernel.afdo (sha256 $(sha256sum "$AFDO_PROFILE" | cut -c1-12))"
elif [ "$AUTOFDO" = 1 ]; then
  warn "gki/aarch64/afdo/kernel.afdo not found, building without AutoFDO profile"
fi
echo "AutoFDO profile: $AFDO_DESC"

# ccache: big win when only KernelSU/SUSFS changed (most objects are reused)
CCACHE_DESC="off"
if [ "$USE_CCACHE" != 0 ] && command -v ccache >/dev/null; then
  # CC only: rust/Makefile uses -Clinker=$(HOSTCC), which breaks on "ccache clang"
  MAKE_ARGS+=(CC="ccache clang")
  export CCACHE_DIR="${CCACHE_DIR:-$CACHE/ccache}"
  export CCACHE_MAXSIZE="${CCACHE_MAXSIZE:-10G}"
  export CCACHE_COMPILERCHECK="string:$CLANG_REV"
  # fresh git checkouts have brand-new mtimes; let direct mode work anyway
  export CCACHE_SLOPPINESS="file_stat_matches,include_file_ctime,include_file_mtime,pch_defines,time_macros,locale"
  [ -s "$AFDO_PROFILE" ] && export CCACHE_EXTRAFILES="$AFDO_PROFILE"
  ccache -z >/dev/null
  CCACHE_DESC="on ($CCACHE_DIR)"
elif [ "$USE_CCACHE" != 0 ]; then
  echo "ccache not installed, building without it"
fi

make "${MAKE_ARGS[@]}" gki_defconfig

# Add baseband_guard to the LSM list without dropping the stock entries
CUR_LSM="$(sed -n 's/^CONFIG_LSM="\(.*\)"$/\1/p' out/.config)"
case ",$CUR_LSM," in *,baseband_guard,*) ;; *)
  scripts/config --file out/.config --set-str LSM "${CUR_LSM:+$CUR_LSM,}baseband_guard" ;;
esac

# Version string
if [ -n "$KERNEL_RELEASE" ]; then
  case "$KERNEL_RELEASE" in "$KVER"*) ;; *) die "kernel_release must start with $KVER" ;; esac
  scripts/config --file out/.config --set-str LOCALVERSION "${KERNEL_RELEASE#"$KVER"}" -d LOCALVERSION_AUTO
  export LOCALVERSION=""   # empty but set -> no scm suffix, no '+'
fi
make "${MAKE_ARGS[@]}" olddefconfig

# Verify that every option we need actually survived Kconfig
fail=0
need_y() { grep -q "^CONFIG_$1=y$" out/.config || { err "CONFIG_$1 is not =y"; fail=1; }; }
need_n() { ! grep -q "^CONFIG_$1=y$" out/.config || { err "CONFIG_$1 should be off"; fail=1; }; }
for o in KSU KSU_SUSFS KSU_SUSFS_SUS_PATH KSU_SUSFS_SUS_MOUNT KSU_SUSFS_SUS_KSTAT KSU_SUSFS_SPOOF_UNAME \
         KSU_SUSFS_HIDE_KSU_SUSFS_SYMBOLS NOMOUNT BBG TCP_CONG_BBR DEFAULT_BBR \
         NETFILTER_XT_TARGET_HL IP_NF_TARGET_TTL IP6_NF_TARGET_HL \
         IP_SET IP_SET_HASH_IP IP_SET_HASH_NET IP_SET_HASH_IPPORT IP_SET_BITMAP_IP NETFILTER_XT_SET \
         OVERLAY_FS CFI_CLANG SHADOW_CALL_STACK MODULES KPROBES; do need_y "$o"; done
need_n KSU_SUSFS_ENABLE_LOG
need_n KSU_SUSFS_OPEN_REDIRECT
need_n KSU_SUSFS_PRIORITY_UID_FILTER
grep -q '^CONFIG_DEFAULT_TCP_CONG="bbr"$' out/.config || { err "default TCP congestion is not bbr"; fail=1; }
grep -q 'baseband_guard' <(grep '^CONFIG_LSM=' out/.config) || { err "baseband_guard missing from CONFIG_LSM"; fail=1; }
[ $fail -eq 0 ] || exit 1
grep -E '^CONFIG_(LSM|LOCALVERSION|LOCALVERSION_AUTO|KSU_SUSFS_OPEN_REDIRECT|DEFAULT_TCP_CONG)=' out/.config || true

# Commit all changes so the version never gets a "-dirty" suffix
grep -qx '/out/' .git/info/exclude 2>/dev/null || echo "/out/" >> .git/info/exclude
# glibc 2.42+ returns const char * from strstr/strchr; host libbpf builds with -Werror
sed -i -E 's/= (strstr|strchr)\(/= (char *)\1(/' tools/lib/bpf/libbpf.c
git add -A >/dev/null 2>&1 || true
git -c user.name=build-user -c user.email=build-user@build-host commit -qm "local build changes" || true
endgroup

# ---------------------------------------------------------------- build
group "Build Image ($JOBS jobs)"
export KBUILD_BUILD_USER=kleaf   # stock banner: kleaf@build-host
export KBUILD_BUILD_HOST=build-host
export SOURCE_DATE_EPOCH="$SRC_EPOCH"
if [ -n "$BUILD_TIMESTAMP" ]; then export KBUILD_BUILD_TIMESTAMP="$BUILD_TIMESTAMP"; fi
# Kleaf builds GKI with gendwarfksyms --stable (honours ANDROID_KABI_* rules).
# Without it the symbol CRCs differ from stock and no vendor module loads.
export KBUILD_GENDWARFKSYMS_STABLE=1
# Objects from an old build without --stable keep their wrong CRCs: clean them once
if [ -d out/arch ] && [ ! -f out/.gendwarfksyms_stable ]; then
  echo "old build output without --stable CRCs, cleaning"
  make "${MAKE_ARGS[@]}" clean >/dev/null
fi
make "${MAKE_ARGS[@]}" -j"$JOBS" KCFLAGS="$KCFLAGS_EXTRA -Wno-error" Image 2>&1 | tee "$WORK/build.log"
touch out/.gendwarfksyms_stable
if [ "$CCACHE_DESC" != off ]; then ccache -s | grep -iE 'hits|misses|cache size' || true; fi
test -f out/arch/arm64/boot/Image
KREL="$(make -s "${MAKE_ARGS[@]}" kernelrelease)"
echo "kernelrelease: $KREL"
case "$KREL" in *dirty*|*+) warn "kernelrelease looks modified: $KREL" ;; esac
endgroup

# ---------------------------------------------------------------- checks
if [ -n "$STOCK_BOOT" ] && [ -f "$STOCK_BOOT" ]; then
  group "Check symbol CRCs against stock kernel"
  python3 -I "$REPO_DIR/scripts/check_crc.py" out/vmlinux.symvers gki/aarch64/symbols "$STOCK_BOOT" \
    || die "symbol CRCs differ from stock: vendor modules would not load, do NOT flash this kernel"
  endgroup
else
  warn "No stock boot.img - symbol CRCs not checked against stock (boot is NOT verified)"
fi
UIDFAKE_DESC="not checked"
if [ -n "$UIDFAKE_KO" ]; then
  group "Check HMA UID Fake module against the new kernel"
  python3 -I "$REPO_DIR/scripts/check_ko.py" "$UIDFAKE_KO" out/vmlinux.symvers || die "$UIDFAKE_KO cannot load on this kernel"
  UIDFAKE_DESC="$(basename "$UIDFAKE_KO"): all imported symbols exported"
  endgroup
fi

# ---------------------------------------------------------------- package
group "Package AnyKernel3"
cd "$WORK"
NAME="OP15_${KREL}_scheme${SCHEME}_$(date -u +%Y%m%d)"
if [ ! -f "$CACHE/ak3/anykernel.sh" ]; then
  rm -rf "$CACHE/ak3"
  retry git clone --depth=1 https://github.com/osm0sis/AnyKernel3.git "$CACHE/ak3"
  rm -rf "$CACHE/ak3"/{.git,.github,README.md,modules,patch,ramdisk}
fi
rm -rf ak3 && cp -R "$CACHE/ak3" ak3
cp "$REPO_DIR/ak3/anykernel.sh" ak3/anykernel.sh
cp common/out/arch/arm64/boot/Image ak3/Image
rm -f "$DIST"/AnyKernel3_*.zip "$DIST"/Image_* "$DIST"/boot_*.img
(cd ak3 && zip -qr9 "$DIST/AnyKernel3_$NAME.zip" .)
cp common/out/arch/arm64/boot/Image "$DIST/Image_$NAME"
cp common/out/.config "$DIST/kernel_scheme$SCHEME.config"
endgroup

# ---------------------------------------------------------------- boot.img (repack stock boot with the new kernel)
BOOT_DESC="not built (no stock boot.img provided)"
if [ -n "$STOCK_BOOT" ] && [ -f "$STOCK_BOOT" ]; then
  group "Repack boot.img"
  MB="$CACHE/mb/magiskboot"
  if [ ! -x "$MB" ]; then
    mkdir -p "$CACHE/mb"
    # Release asset names carry the version (Magisk-v30.6.apk): ask the API for the URL
    MAGISK_URL="$(curl -fsSL ${GH_TOKEN:+-H "Authorization: Bearer $GH_TOKEN"} https://api.github.com/repos/topjohnwu/Magisk/releases/latest \
      | python3 -I -c 'import json,sys; print(next(a["browser_download_url"] for a in json.load(sys.stdin)["assets"] if a["name"].startswith("Magisk-v") and a["name"].endswith(".apk")))')"
    retry curl -fL --retry 3 -o "$CACHE/mb/magisk.apk" "$MAGISK_URL"
    unzip -p "$CACHE/mb/magisk.apk" lib/x86_64/libmagiskboot.so > "$MB"
    chmod +x "$MB"
  fi
  rm -rf "$WORK/bootwork" && mkdir -p "$WORK/bootwork" && cd "$WORK/bootwork"
  cp "$STOCK_BOOT" stock.img
  "$MB" unpack -h stock.img 2>&1 | tee unpack.log
  [ -f kernel ] || die "stock boot.img has no kernel (wrong image? init_boot/vendor_boot do not work)"
  grep -E 'HEADER_VER|OS_VERSION|OS_PATCH_LEVEL|KERNEL_FMT|cmdline' unpack.log || true
  cp "$WORK/common/out/arch/arm64/boot/Image" kernel
  "$MB" repack stock.img "$DIST/boot_$NAME.img"
  BOOT_DESC="repacked from stock boot.img (sha256 $(sha256sum stock.img | cut -c1-16)...)"
  cd "$WORK"
  endgroup
else
  warn "No stock boot.img, skipping boot.img (AnyKernel3 zip and Image are still built)"
fi

group "Build info"
cat > "$DIST/build-info_scheme$SCHEME.txt" <<EOF
scheme          : A (NoMount, SUSFS OPEN_REDIRECT off)
kernelrelease   : $KREL
source          : $SRC_OWNER/android_kernel_common_oneplus_sm8850 @ $SRC_COMMIT
source commit   : $SRC_SUBJECT
KernelSU        : tiann/KernelSU $KSU_REF ($KSU_DESC)
SUSFS           : simonpunk/susfs4ksu $SUSFS_REF ($SUSFS_DESC)
NoMount         : $NOMOUNT_DESC
OverlayFS       : CONFIG_OVERLAY_FS=y (built-in)
Baseband-guard  : $BBG_DESC
Built in        : unicode bypass fix$([ "$FGETPRIORITY" = 1 ] && echo ", fgetpriority v0.0.4")
Blocked modules : ${BLOCK_MODULES:-(none)}
UID hiding      : $([ "$FGETPRIORITY" = 1 ] && echo "fgetpriority v0.0.4 (built in) + ")HMA UID Fake KernelSU module; $UIDFAKE_DESC
clang           : $(clang --version | head -n1)
rustc           : $(rustc --version)
AutoFDO profile : $AFDO_DESC
KCFLAGS         : $KCFLAGS_EXTRA -Wno-error
ccache          : $CCACHE_DESC
boot.img        : $BOOT_DESC
Image sha256    : $(sha256sum "$DIST/Image_$NAME" | cut -d' ' -f1)
EOF
cat "$DIST/build-info_scheme$SCHEME.txt"
ls -la "$DIST"
endgroup
