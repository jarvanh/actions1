#!/bin/bash
# 递归叶子折叠（2027-01-02）: 沃盘禁名目录 → 对根 <hash8(rel)> 目录。
# hash 公式与 prebuild_dirs.sh 一致（md5(相对对根路径)[:8]）。
# 用法: leaf_fold_r.sh <src_abs_dir> <rel_prefix>   （RCLONE_CONFIG 需含 onedrive/openlist 段）
# 教训:
#   - rclone --timeout 必须 3m 级: 15m 让挂死请求拖 47min 零推进（韩国名模实证）;
#   - 敏感词目录逐层下钻（「一次完美的SM调教」嵌套「草榴社區_files」两层都要折叠）;
#   - 断点续传: 每目录先 size 对比, dst>=src 即 SKIP。
CONF=/tmp/ol-lv/merged.conf
DST=openlist:wopan175/1
walk() {
  local abs="$1" rel="$2"
  local files
  files=$(rclone --config "$CONF" lsjson "$abs" --files-only 2>/dev/null | python3 -c "import json,sys;print(len(json.load(sys.stdin)))" 2>/dev/null)
  if [ "${files:-0}" -gt 0 ]; then
    local h=$(printf '%s' "$rel" | md5sum | cut -c1-8)
    local dst_n=$(rclone --config "$CONF" size "$DST/$h" --json 2>/dev/null | python3 -c "import json,sys;print(json.load(sys.stdin)['count'])" 2>/dev/null)
    if [ "${dst_n:-0}" -ge "${files}" ] 2>/dev/null; then echo "SKIP $rel ($dst_n/$files)"; return; fi
    echo "FOLD $rel -> $h ($files files)"
    rclone --config "$CONF" copy "$abs" "$DST/$h" --transfers 4 --checkers 8 --retries 3 --low-level-retries 5 --timeout 15m --contimeout 30s 2>&1 | grep -c "409 Conflict" | xargs -I{} echo "  409x{}"
  fi
  while IFS= read -r d; do
    [ -z "$d" ] && continue; d="${d%/}"
    walk "$abs/$d" "$rel/$d"
  done < <(rclone --config "$CONF" lsf "$abs" --max-depth 1 --dirs-only 2>/dev/null)
}
walk "$1" "$2"
