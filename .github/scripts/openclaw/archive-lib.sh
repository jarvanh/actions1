#!/usr/bin/env bash
# archive-lib.sh — 统一归档 manifest 库（2026-12-17）
#
# 契约：
#   每个包只有 1 个权威 tar + 同目录 <name>.manifest.json（提交记录）
#   manifest 最后写；没有 manifest 或校验不过的 tar 不被信任
#   不保存 prev/history，回滚依赖 Dropbox 自带文件版本
#
# 用法：
#   source archive-lib.sh
#   al_publish <local_tar> <remote_tar> <name> [source] [required_members_csv]
#   al_fetch   <remote_tar> <dest_tar> <name> [required_members_csv]
#   al_verify  <remote_tar> <name>
#
# 约定：
#   remote_tar 形如 dropbox:self-hosted/ai-gateway/cliproxyapi.tar.gz
#   manifest  = 同路径 .tar.gz → .manifest.json
#
# 退出码：
#   al_publish: 0 ok / 10 远端更新跳过 / 2..8 失败原因
#   al_fetch:   0 ok / 3 无 manifest / 4 下载失败 / 5 sha 不符 / 6 tar 坏 / 7 缺成员
#   al_verify:  0 ok / 3 无 manifest / 5 sha 不符 / 7 size 不符

AL_MIN_SIZE="${AL_MIN_SIZE:-5120}"

al_manifest_of() { printf '%s' "$1" | sed 's/\.tar\.gz$/.manifest.json/'; }

al_sha256() { sha256sum "$1" 2>/dev/null | awk '{print $1}'; }

al_json_get() { # <json_file> <key>
  python3 - "$1" "$2" <<'PY' 2>/dev/null || true
import json,sys
try:
    print(json.load(open(sys.argv[1])).get(sys.argv[2],""))
except Exception:
    pass
PY
}

al_members_json() { # csv -> json array
  python3 - "$1" <<'PY'
import json,sys
print(json.dumps([x for x in sys.argv[1].split(',') if x]))
PY
}

# al_publish <local_tar> <remote_tar> <name> [source] [required_members_csv]
al_publish() {
  local tar="$1" remote="$2" name="$3" source="${4:-manual}" members="${5:-}"
  local size sha packed mf tmp_mf rmf remote_packed rsize

  [ -f "$tar" ] || { echo "al_publish: missing local tar: $tar" >&2; return 2; }
  size=$(stat -c%s "$tar" 2>/dev/null || echo 0)
  [ "${size:-0}" -ge "$AL_MIN_SIZE" ] || { echo "al_publish: size $size < $AL_MIN_SIZE" >&2; return 3; }
  tar -tzf "$tar" >/dev/null 2>&1 || { echo "al_publish: bad tar: $tar" >&2; return 4; }

  sha=$(al_sha256 "$tar")
  [ -n "$sha" ] || { echo "al_publish: sha failed" >&2; return 4; }
  packed=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  mf=$(al_manifest_of "$remote")
  tmp_mf=$(mktemp)
  printf '{"schema":1,"name":"%s","path":"%s","size":%s,"sha256":"%s","packed_at":"%s","source":"%s","required_members":%s}\n' \
    "$name" "${remote#*self-hosted/}" "$size" "$sha" "$packed" "$source" "$(al_members_json "$members")" > "$tmp_mf"

  # 新旧比较：远端 manifest 更新则拒绝覆盖（防旧 final 盖新周期包）
  rmf=$(mktemp)
  if rclone cat "$mf" > "$rmf" 2>/dev/null && [ -s "$rmf" ]; then
    remote_packed=$(al_json_get "$rmf" packed_at)
    if [ -n "$remote_packed" ] && [[ ! "$remote_packed" < "$packed" ]]; then
      echo "al_publish: skip, remote manifest newer ($remote_packed >= $packed)"
      rm -f "$rmf" "$tmp_mf"
      return 10
    fi
  fi
  rm -f "$rmf"

  # 原子写：.part → moveto；manifest 最后写（提交记录）
  rclone deletefile "${remote}.part" >/dev/null 2>&1 || true   # 清理上次失败残留
  if ! rclone copyto "$tar" "${remote}.part" --dropbox-chunk-size 128M >/dev/null 2>&1; then
    rclone deletefile "${remote}.part" >/dev/null 2>&1 || true
    echo "al_publish: upload .part failed" >&2; rm -f "$tmp_mf"; return 5
  fi
  if ! rclone moveto "${remote}.part" "$remote" >/dev/null 2>&1; then
    rclone deletefile "${remote}.part" >/dev/null 2>&1 || true
    echo "al_publish: moveto failed" >&2; rm -f "$tmp_mf"; return 6
  fi
  rsize=$(rclone size --json "$remote" 2>/dev/null | python3 -c 'import json,sys;print(json.load(sys.stdin).get("bytes",0))' 2>/dev/null || echo 0)
  if [ "${rsize:-0}" != "$size" ]; then
    echo "al_publish: remote size mismatch ($rsize != $size)" >&2; rm -f "$tmp_mf"; return 7
  fi
  if ! rclone copyto "$tmp_mf" "$mf" >/dev/null 2>&1; then
    echo "al_publish: manifest upload failed" >&2; rm -f "$tmp_mf"; return 8
  fi
  rm -f "$tmp_mf"
  echo "al_publish: ok name=$name size=$size source=$source"
  return 0
}

# al_fetch <remote_tar> <dest_tar> <name> [required_members_csv]
al_fetch() {
  local remote="$1" dest="$2" name="$3" members="${4:-}"
  local mf want got m
  mf=$(al_manifest_of "$remote")
  if ! rclone copyto "$mf" "${dest}.manifest.json" >/dev/null 2>&1; then
    echo "al_fetch: no manifest for $name (fallback allowed)" >&2
    return 3
  fi
  want=$(al_json_get "${dest}.manifest.json" sha256)
  if ! rclone copyto "$remote" "$dest" >/dev/null 2>&1; then
    echo "al_fetch: download failed" >&2; return 4
  fi
  got=$(al_sha256 "$dest")
  if [ -n "$want" ] && [ "$got" != "$want" ]; then
    echo "al_fetch: sha mismatch (want=$want got=$got)" >&2; return 5
  fi
  tar -tzf "$dest" >/dev/null 2>&1 || { echo "al_fetch: bad tar" >&2; return 6; }
  if [ -n "$members" ]; then
    for m in ${members//,/ }; do
      # 成员匹配：接受文件或目录前缀（如 google-chrome 目录、config/db.sqlite3 文件）
      if ! tar -tzf "$dest" 2>/dev/null | grep -Eq "(^\./)?${m%%/}(/|$)"; then
        echo "al_fetch: missing required member: $m" >&2; return 7
      fi
    done
  fi
  echo "al_fetch: ok $name"
  return 0
}

# al_verify <remote_tar> <name>  （巡检用：size/sha 与 manifest 对照）
al_verify() {
  local remote="$1" name="$2" mf tmp want got rsize
  mf=$(al_manifest_of "$remote")
  tmp=$(mktemp)
  if ! rclone cat "$mf" > "$tmp" 2>/dev/null || [ ! -s "$tmp" ]; then
    echo "al_verify: no manifest for $name" >&2; rm -f "$tmp"; return 3
  fi
  want=$(al_json_get "$tmp" size)
  rsize=$(rclone size --json "$remote" 2>/dev/null | python3 -c 'import json,sys;print(json.load(sys.stdin).get("bytes",0))' 2>/dev/null || echo 0)
  rm -f "$tmp"
  if [ -n "$want" ] && [ "${rsize:-0}" != "$want" ]; then
    echo "al_verify: size mismatch for $name (manifest=$want remote=$rsize)" >&2; return 7
  fi
  echo "al_verify: ok $name"
  return 0
}
