#!/usr/bin/env bash
set -euo pipefail

: "${SRC:?SRC is required}"
: "${DST:?DST is required}"
: "${GH_TOKEN:?GH_TOKEN is required}"

ADD_SOURCE_LINE="${ADD_SOURCE_LINE:-true}"

if [[ "$ADD_SOURCE_LINE" != "true" ]]; then
  echo "add_source_line is disabled for $DST, skipping."
  exit 0
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

SRC_URL="https://github.com/${SRC}"

# 按 README 格式生成来源行：Markdown 用引用块，其余（如 .rst）用纯文本。
build_source_line() {
  case "$1" in
    *.md|*.markdown|*.mdown|*.mkd)
      printf '> 镜像自 [%s](%s)，原仓库更新由 GitHub Actions 自动同步。' "${SRC}" "${SRC_URL}"
      ;;
    *)
      printf '镜像自：%s （原仓库更新由 GitHub Actions 自动同步）' "${SRC_URL}"
      ;;
  esac
}

# README 只在默认分支渲染，所以只改默认分支。
DEFAULT_BRANCH="$(gh api "repos/${DST}" --jq '.default_branch')"

# 找到目标仓库当前生效的 README（可能是 README.md / README.rst / docs/README.md）。
README_META="$(
  gh api "repos/${DST}/readme" --jq '[.path, .sha] | @tsv' 2>/dev/null || true
)"

CURRENT_FILE="$TMP_DIR/readme.current"
NEW_FILE="$TMP_DIR/readme.new"

if [[ -z "$README_META" ]]; then
  # 目标仓库还没有 README：新建一个根目录 README.md。
  README_PATH="README.md"
  README_SHA=""
  printf '%s\n\n# %s\n' "$(build_source_line "$README_PATH")" "${DST##*/}" > "$NEW_FILE"
  echo "No README in $DST, creating $README_PATH ..."
else
  IFS=$'\t' read -r README_PATH README_SHA <<<"$README_META"

  gh api -H "Accept: application/vnd.github.raw" "repos/${DST}/readme" > "$CURRENT_FILE"

  # 已经带有来源行时不重复提交。
  if [[ "$(head -n 1 "$CURRENT_FILE")" == "$(build_source_line "$README_PATH")" ]]; then
    echo "Source line already present in $README_PATH, nothing to do."
    exit 0
  fi

  # 只在开头加一行，其余内容保持与源仓库一致。
  # 每轮 git mirror 的 force push 都会覆盖掉这一行，所以这里每次都要补回。
  { printf '%s\n\n' "$(build_source_line "$README_PATH")"; cat "$CURRENT_FILE"; } > "$NEW_FILE"
  echo "Prepending source line to $README_PATH ..."
fi

# 路径按段做 URL 编码，保留 "/"。
README_API_PATH="$(
  jq -rn --arg p "$README_PATH" '$p | split("/") | map(@uri) | join("/")'
)"

PAYLOAD="$TMP_DIR/payload.json"
jq -n \
  --arg message "docs: 标注镜像来源 ${SRC}" \
  --arg branch "$DEFAULT_BRANCH" \
  --arg sha "$README_SHA" \
  --rawfile content "$NEW_FILE" \
  '({message: $message, content: ($content | @base64), branch: $branch}
    + (if $sha == "" then {} else {sha: $sha} end))' > "$PAYLOAD"

gh api --method PUT "repos/${DST}/contents/${README_API_PATH}" --input "$PAYLOAD" >/dev/null

echo "README source line applied: $SRC -> $DST (${DEFAULT_BRANCH}:${README_PATH})"
