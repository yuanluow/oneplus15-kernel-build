#!/usr/bin/env bash
# Print the current state of every input the kernel is built from, one "name: value" per line.
# The scheduled workflow compares this with upstream.txt of the latest release and only builds
# when something changed. Also usable by hand: ./scripts/upstream.sh
set -euo pipefail

SRC_OWNER="${SRC_OWNER:-OnePlusOSS}"
SRC_BRANCH="oneplus/sm8850_b_16.0.0_oneplus_15"
SUSFS_REF="${SUSFS_REF:-gki-android16-6.12}"
KSU_REF="${KSU_REF:-release}"
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

head_of() { # url ref -> commit (empty if missing)
  git ls-remote "$1" "$2" 2>/dev/null | awk 'NR==1 {print $1}'
}
latest_tag() { # url -> newest tag by version order
  git ls-remote --tags --refs "$1" 2>/dev/null | sed 's|.*refs/tags/||' | sort -V | tail -n1
}
last_commit_in() { # owner/repo ref path -> newest commit on ref that touches path (empty on API failure)
  curl -fsSL ${GH_TOKEN:+-H "Authorization: Bearer $GH_TOKEN"} \
    "https://api.github.com/repos/$1/commits?sha=$2&path=$3&per_page=1" 2>/dev/null \
    | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print(d[0]["sha"] if d else "")' 2>/dev/null || true
}

OP="https://github.com/OnePlusOSS/android_kernel_common_oneplus_sm8850.git"
echo "oneplus_source: $(head_of "$OP" "refs/heads/$SRC_BRANCH")"
if [ "$SRC_OWNER" != OnePlusOSS ]; then
  echo "fork_source: $(head_of "https://github.com/$SRC_OWNER/android_kernel_common_oneplus_sm8850.git" "refs/heads/$SRC_BRANCH")"
fi
# A new OnePlus 15 branch (e.g. a new Android/OxygenOS base) shows up here
echo "oneplus15_branches: $(git ls-remote --heads "$OP" 2>/dev/null | sed -n 's|.*refs/heads/||p' | grep -E 'oneplus_15$' | sort | tr '\n' ' ' | sed 's/ $//')"
echo "kernel_manifest: $(head_of https://github.com/OnePlusOSS/kernel_manifest.git refs/heads/oneplus/sm8850)"
# KernelSU: by default the newest release tag, so the kernel matches the newest manager.
# With a branch, only commits touching kernel/ count: manager/ksud/website commits
# do not change the build, so they must not trigger one.
if [ "$KSU_REF" = release ]; then
  tag="$(git ls-remote --tags --refs https://github.com/tiann/KernelSU.git 'v*' | sed 's|.*refs/tags/||' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n1)"
  echo "kernelsu: $tag $(head_of https://github.com/tiann/KernelSU.git "refs/tags/$tag")"
else
  ksu="$(last_commit_in tiann/KernelSU "$KSU_REF" kernel)"
  echo "kernelsu: ${ksu:-$(head_of https://github.com/tiann/KernelSU.git "refs/heads/$KSU_REF")}"
fi
echo "susfs: $(head_of https://gitlab.com/simonpunk/susfs4ksu.git "refs/heads/$SUSFS_REF")"
echo "nomount: $(latest_tag https://github.com/maxsteeel/nomount.git)"
echo "baseband_guard: $(head_of https://github.com/vc-teahouse/Baseband-guard.git refs/heads/main)"
# This repository's own build recipe: a change to the scripts, patches or configs is a reason
# to rebuild too. Hash of the tracked file contents, so it is the same locally and in CI.
if git -C "$REPO_DIR" rev-parse --git-dir >/dev/null 2>&1; then
  echo "recipe: $(git -C "$REPO_DIR" ls-files -s scripts patches configs ak3 | git hash-object --stdin | cut -c1-12)"
fi
