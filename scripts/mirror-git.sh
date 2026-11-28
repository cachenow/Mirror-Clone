#!/usr/bin/env bash
set -euo pipefail

: "${SRC:?SRC is required}"
: "${DST:?DST is required}"
: "${MIRROR_ID:?MIRROR_ID is required}"
: "${GH_TOKEN:?GH_TOKEN is required}"

CACHE_DIR=".mirror-cache/${MIRROR_ID}.git"
SRC_URL="https://github.com/${SRC}.git"
DST_URL="https://x-access-token:${GH_TOKEN}@github.com/${DST}.git"

mkdir -p ".mirror-cache"

if [[ ! -d "$CACHE_DIR" ]]; then
  echo "Initializing bare cache for $SRC"
  git init --bare "$CACHE_DIR"
fi

# 只镜像 heads + tags，避免复制 GitHub 的内部 refs（如 pull refs）。
if git -C "$CACHE_DIR" remote get-url upstream >/dev/null 2>&1; then
  git -C "$CACHE_DIR" remote set-url upstream "$SRC_URL"
else
  git -C "$CACHE_DIR" remote add upstream "$SRC_URL"
fi

git -C "$CACHE_DIR" config --unset-all remote.upstream.fetch 2>/dev/null || true
git -C "$CACHE_DIR" config --add remote.upstream.fetch '+refs/heads/*:refs/heads/*'
git -C "$CACHE_DIR" config --add remote.upstream.fetch '+refs/tags/*:refs/tags/*'

echo "Fetching changes from $SRC ..."
git -C "$CACHE_DIR" fetch --prune --force upstream

echo "Pushing changed branches/tags to $DST ..."
git -C "$CACHE_DIR" push --prune --force "$DST_URL" \
  '+refs/heads/*:refs/heads/*' \
  '+refs/tags/*:refs/tags/*'

echo "Git mirror complete: $SRC -> $DST"
