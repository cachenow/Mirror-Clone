#!/usr/bin/env bash
set -euo pipefail

: "${SRC:?SRC is required}"
: "${DST:?DST is required}"
: "${GH_TOKEN:?GH_TOKEN is required}"

DELETE_ORPHAN_RELEASES="${DELETE_ORPHAN_RELEASES:-false}"

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "$TMP_ROOT"' EXIT

src_releases="$TMP_ROOT/src-releases.jsonl"
dst_releases="$TMP_ROOT/dst-releases.jsonl"

# --paginate 可能产生多个 JSON 数组；jq 会逐个处理每个顶层数组。
gh api --paginate "repos/${SRC}/releases?per_page=100" \
  | jq -c '.[]' > "$src_releases"

gh api --paginate "repos/${DST}/releases?per_page=100" \
  | jq -c '.[]' > "$dst_releases"

# 记录源仓库真正的 Latest Release。若源仓库没有正式 release，接口会返回 404。
src_latest_tag="$(
  gh api "repos/${SRC}/releases/latest" --jq '.tag_name' 2>/dev/null || true
)"

find_dst_release() {
  local tag="$1"
  jq -c --arg tag "$tag" 'select(.tag_name == $tag)' "$dst_releases" | head -n 1
}

refresh_dst_release() {
  local release_id="$1"
  gh api "repos/${DST}/releases/${release_id}"
}

json_bool() {
  [[ "$1" == "true" ]] && printf 'true' || printf 'false'
}

while IFS= read -r src_release; do
  [[ -z "$src_release" ]] && continue

  tag="$(jq -r '.tag_name' <<<"$src_release")"
  name="$(jq -r '.name // .tag_name' <<<"$src_release")"
  body="$(jq -r '.body // ""' <<<"$src_release")"
  draft="$(jq -r '.draft' <<<"$src_release")"
  prerelease="$(jq -r '.prerelease' <<<"$src_release")"

  echo "== Release: $tag =="

  dst_release="$(find_dst_release "$tag" || true)"

  if [[ -z "$dst_release" ]]; then
    payload="$TMP_ROOT/create.json"
    jq -n \
      --arg tag "$tag" \
      --arg name "$name" \
      --arg body "$body" \
      --argjson draft "$(json_bool "$draft")" \
      --argjson prerelease "$(json_bool "$prerelease")" \
      '{
        tag_name: $tag,
        name: $name,
        body: $body,
        draft: $draft,
        prerelease: $prerelease,
        make_latest: "false"
      }' > "$payload"

    echo "Creating release $tag ..."
    dst_release="$(gh api --method POST "repos/${DST}/releases" --input "$payload")"
    echo "$dst_release" >> "$dst_releases"
  else
    dst_id="$(jq -r '.id' <<<"$dst_release")"
    dst_name="$(jq -r '.name // .tag_name' <<<"$dst_release")"
    dst_body="$(jq -r '.body // ""' <<<"$dst_release")"
    dst_draft="$(jq -r '.draft' <<<"$dst_release")"
    dst_prerelease="$(jq -r '.prerelease' <<<"$dst_release")"

    if [[ "$name" != "$dst_name" || "$body" != "$dst_body" || "$draft" != "$dst_draft" || "$prerelease" != "$dst_prerelease" ]]; then
      payload="$TMP_ROOT/edit.json"
      jq -n \
        --arg name "$name" \
        --arg body "$body" \
        --argjson draft "$(json_bool "$draft")" \
        --argjson prerelease "$(json_bool "$prerelease")" \
        '{
          name: $name,
          body: $body,
          draft: $draft,
          prerelease: $prerelease,
          make_latest: "false"
        }' > "$payload"

      echo "Updating release metadata $tag ..."
      dst_release="$(gh api --method PATCH "repos/${DST}/releases/${dst_id}" --input "$payload")"
    fi
  fi

  dst_id="$(jq -r '.id' <<<"$dst_release")"

  # 刷新，确保 assets 是最新的。
  dst_release="$(refresh_dst_release "$dst_id")"

  # 新增/替换发生变化的 asset。
  while IFS= read -r src_asset; do
    [[ -z "$src_asset" ]] && continue

    asset_id="$(jq -r '.id' <<<"$src_asset")"
    asset_name="$(jq -r '.name' <<<"$src_asset")"
    src_size="$(jq -r '.size' <<<"$src_asset")"
    src_digest="$(jq -r '.digest // ""' <<<"$src_asset")"

    dst_asset="$(
      jq -c --arg name "$asset_name" \
        '.assets[]? | select(.name == $name)' <<<"$dst_release" | head -n 1
    )"

    needs_upload="true"

    if [[ -n "$dst_asset" ]]; then
      dst_size="$(jq -r '.size' <<<"$dst_asset")"
      dst_digest="$(jq -r '.digest // ""' <<<"$dst_asset")"

      if [[ -n "$src_digest" && -n "$dst_digest" ]]; then
        [[ "$src_digest" == "$dst_digest" ]] && needs_upload="false"
      elif [[ "$src_size" == "$dst_size" ]]; then
        # 老 API 没有 digest 时，以 size 作为退化判断。
        needs_upload="false"
      fi
    fi

    if [[ "$needs_upload" == "true" ]]; then
      echo "Syncing asset: $asset_name"

      asset_file="$TMP_ROOT/asset-${asset_id}"
      gh api \
        -H "Accept: application/octet-stream" \
        "repos/${SRC}/releases/assets/${asset_id}" > "$asset_file"

      # 保留原始文件名给 gh release upload。
      upload_path="$TMP_ROOT/$asset_name"
      mkdir -p "$(dirname "$upload_path")"
      mv "$asset_file" "$upload_path"

      gh release upload "$tag" "$upload_path" \
        --repo "$DST" \
        --clobber

      rm -f "$upload_path"
    fi
  done < <(jq -c '.assets[]?' <<<"$src_release")

  # 删除目标中已被上游删除的 assets，使单个 release 更接近 1:1。
  dst_release="$(refresh_dst_release "$dst_id")"

  while IFS= read -r dst_asset; do
    [[ -z "$dst_asset" ]] && continue

    dst_asset_id="$(jq -r '.id' <<<"$dst_asset")"
    dst_asset_name="$(jq -r '.name' <<<"$dst_asset")"

    if ! jq -e --arg name "$dst_asset_name" \
      '.assets[]? | select(.name == $name)' <<<"$src_release" >/dev/null; then
      echo "Deleting orphan asset: $dst_asset_name"
      gh api --method DELETE "repos/${DST}/releases/assets/${dst_asset_id}"
    fi
  done < <(jq -c '.assets[]?' <<<"$dst_release")

done < "$src_releases"

# 可选：删除目标仓库里上游已经不存在的 release。
if [[ "$DELETE_ORPHAN_RELEASES" == "true" ]]; then
  while IFS= read -r dst_release; do
    [[ -z "$dst_release" ]] && continue

    tag="$(jq -r '.tag_name' <<<"$dst_release")"
    dst_id="$(jq -r '.id' <<<"$dst_release")"

    if ! jq -e --arg tag "$tag" \
      'select(.tag_name == $tag)' "$src_releases" >/dev/null; then
      echo "Deleting orphan release: $tag"
      gh api --method DELETE "repos/${DST}/releases/${dst_id}"
    fi
  done < "$dst_releases"
fi

# 所有 release 都同步完成后，再把源仓库的 Latest 精确映射到目标仓库。
# 同步过程中 create/update 始终使用 make_latest=false，避免旧 release 因处理顺序抢占 Latest。
if [[ -n "$src_latest_tag" ]]; then
  latest_dst_release="$(find_dst_release "$src_latest_tag" || true)"

  if [[ -z "$latest_dst_release" ]]; then
    echo "Warning: source latest release not found in destination: $src_latest_tag" >&2
  else
    latest_dst_id="$(jq -r '.id' <<<"$latest_dst_release")"
    dst_latest_tag="$(
      gh api "repos/${DST}/releases/latest" --jq '.tag_name' 2>/dev/null || true
    )"

    if [[ "$dst_latest_tag" != "$src_latest_tag" ]]; then
      payload="$TMP_ROOT/latest.json"
      jq -n '{make_latest: "true"}' > "$payload"

      echo "Setting latest release: $src_latest_tag"
      gh api --method PATCH \
        "repos/${DST}/releases/${latest_dst_id}" \
        --input "$payload" >/dev/null
    fi
  fi
fi

echo "Release mirror complete: $SRC -> $DST"
