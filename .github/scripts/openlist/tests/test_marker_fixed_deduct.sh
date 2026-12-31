#!/bin/bash
# ===== 锁定: 「fixed 替代名抵扣缺口」（2026-12-31 主人拍板）=====
#
# 背景（结构性空转）:
#   save_sync_marker 的完成判据是「目标端文件数 ≥ 源端文件数」的精确原名校验。
#   被修复过的文件以**短哈希替代名**落盘并记入 marker.fixed_files（同时进入
#   filter 保护，sync 不再传、也不当孤儿删），但 dest_count 按原名统计 ⇒
#   只要还有 1 个替代名文件，顶层 marker 的 last_success 永远写不了 ⇒
#   1d-skip 永不生效 ⇒ 每轮全量重列这棵大树（16 对顶层 marker 仅 2 对有
#   last_success，其余 14 对 fixed_count 20~77 但 last_success 恒空）。
#
# 契约（本次改动）:
#   D1 缺口（source_count - dest_count）> 0 且 ≤ 已记账且原名仍未落位的修复条数
#      （carried_count）⇒ 视为完成: 写 last_success + marker_completion_basis=fixed_deducted
#   D2 缺口 > carried_count ⇒ 照旧拒写（缺失是真缺口，不是记账能盖的）
#   D3 已对齐（原名已落位）的修复条目不参与抵扣（carried 会剔掉它们）
#   D4 无旧 marker（无记账）⇒ 照旧拒写
#   D5 开关 OPENLIST_MARKER_FIXED_DEDUCT=0 ⇒ 回退旧严格口径（拒写）
#   D6 缺口 ≤ 0（正常对齐）⇒ 不写 marker_completion_basis 字段（不污染正常 marker）
#
# 用法: bash test_marker_fixed_deduct.sh   （退出码 0=全过）
set -u
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TESTS_DIR/../../../.." && pwd)"

source "$REPO_ROOT/.github/scripts/openlist/utils.sh"
source "$REPO_ROOT/.github/scripts/openlist/rclone_query.sh"
source "$REPO_ROOT/.github/scripts/openlist/sync_marker.sh"

timeout() { shift; "$@"; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
MPATH="$(get_marker_path "taskD" "openlist:dst")"
MARKER_FILE="$WORK/$(basename "$MPATH")"
RCAT_N="$WORK/rcat_n"

# 桩: rcat 只把「本 marker 路径」的写入落到 MARKER_FILE（source listing 快照等
#   其它路径吞掉，否则会把 marker 覆盖成快照内容 —— 冒烟时踩过）
rclone() {
  case "$1" in
    cat) cat "$MARKER_FILE" 2>/dev/null ;;
    rcat)
      local _p="${2:-}"
      if [ "$_p" = "$MPATH" ]; then
        cat > "$MARKER_FILE"
        local _n=0; [ -f "$RCAT_N" ] && _n=$(cat "$RCAT_N"); echo $((_n+1)) > "$RCAT_N"
      else
        cat >/dev/null
      fi ;;
    lsjson)
      # 含 aligned 的原始路径视作「原名已落位」
      case "$2" in
        *aligned*) echo '[{"Path":"aligned.bin","Size":1}]' ;;
        *) echo '[]' ;;
      esac ;;
    size)
      case "$2" in
        onedrive:src*) echo '{"bytes":1000,"count":42}' ;;
        *) echo '{"bytes":900,"count":40}' ;;
      esac ;;
    lsf) printf 'dir1/\n' ;;
    mkdir|deletefile) return 0 ;;
    *) return 0 ;;
  esac
}

put_marker() { printf '%s' "$1" > "$MARKER_FILE"; : > "$RCAT_N"; }

# ── D1: 缺口 2 ⊆ 记账 2 ⇒ 写 last_success + basis ──
put_marker '{"last_success":"2020-01-01T00:00:00Z","source_count":100,"fixed_files":[{"original":"miss1.bin","alternative":"alt1","size_bytes":10},{"original":"miss2.bin","alternative":"alt2","size_bytes":10}],"fix_blacklist":{}}'
OUT=$(save_sync_marker "onedrive:src" "openlist:dst" "taskD" 2>&1); RC=$?
[ "$RC" -eq 0 ] && ok "D1a 缺口⊆记账 ⇒ 返回 0（marker 已写）" || bad "D1a: rc=$RC"
echo "$OUT" | grep -q "⊆ 已记账修复" && ok "D1b 抵扣日志可见（可观测）" || bad "D1b: $OUT"
if jq -e '.last_success != null and .marker_completion_basis == "fixed_deducted"' "$MARKER_FILE" >/dev/null 2>&1; then
  ok "D1c marker 带 last_success + marker_completion_basis=fixed_deducted"
else
  bad "D1c: $(jq -c '{ls:.last_success,b:.marker_completion_basis}' "$MARKER_FILE" 2>/dev/null)"
fi

# ── D2: 缺口 2 > 记账 1 ⇒ 拒写 ──
put_marker '{"last_success":"2020-01-01T00:00:00Z","source_count":100,"fixed_files":[{"original":"miss1.bin","alternative":"alt1","size_bytes":10}],"fix_blacklist":{}}'
OUT=$(save_sync_marker "onedrive:src" "openlist:dst" "taskD" 2>&1); RC=$?
[ "$RC" -ne 0 ] && ok "D2a 缺口>记账 ⇒ 返回非零" || bad "D2a: rc=$RC"
echo "$OUT" | grep -q "拒绝写入同步标记" && ok "D2b 拒写日志在" || bad "D2b"
jq -e 'has("last_success") | not' "$MARKER_FILE" >/dev/null 2>&1 \
  && ok "D2c 拒写时旧 last_success 已作废（下轮放行真同步）" || bad "D2c: $(head -c 200 "$MARKER_FILE")"

# ── D3: 记账条目原名已落位（aligned）⇒ 不参与抵扣 ⇒ 拒写 ──
put_marker '{"last_success":"2020-01-01T00:00:00Z","source_count":100,"fixed_files":[{"original":"aligned1.bin","alternative":"alt1","size_bytes":10},{"original":"aligned2.bin","alternative":"alt2","size_bytes":10}],"fix_blacklist":{}}'
OUT=$(save_sync_marker "onedrive:src" "openlist:dst" "taskD" 2>&1); RC=$?
[ "$RC" -ne 0 ] && ok "D3 已对齐条目不抵扣（carried=0 → 仍拒写）" || bad "D3: rc=$RC out=$OUT"

# ── D4: 无旧 marker（无记账）⇒ 拒写 ──
put_marker '{}'
OUT=$(save_sync_marker "onedrive:src" "openlist:dst" "taskD" 2>&1); RC=$?
[ "$RC" -ne 0 ] && ok "D4 无旧 marker ⇒ 拒写" || bad "D4: rc=$RC"

# ── D5: 开关=0 ⇒ 回退旧严格口径 ──
put_marker '{"last_success":"2020-01-01T00:00:00Z","source_count":100,"fixed_files":[{"original":"miss1.bin","alternative":"alt1","size_bytes":10},{"original":"miss2.bin","alternative":"alt2","size_bytes":10}],"fix_blacklist":{}}'
OUT=$(OPENLIST_MARKER_FIXED_DEDUCT=0 save_sync_marker "onedrive:src" "openlist:dst" "taskD" 2>&1); RC=$?
[ "$RC" -ne 0 ] && ok "D5 开关=0 ⇒ 旧严格口径（拒写）" || bad "D5: rc=$RC"

# ── D6: 缺口 ≤ 0（目标端对齐）⇒ 正常写、不写 basis 字段 ──
# 桩改 dest 计数=42（与源端相等）
rclone() {
  case "$1" in
    cat) cat "$MARKER_FILE" 2>/dev/null ;;
    rcat) if [ "${2:-}" = "$MPATH" ]; then cat > "$MARKER_FILE"; else cat >/dev/null; fi ;;
    lsjson) echo '[]' ;;
    size) echo '{"bytes":1000,"count":42}' ;;
    lsf) printf 'dir1/\n' ;;
    *) return 0 ;;
  esac
}
put_marker '{"last_success":"2020-01-01T00:00:00Z","source_count":100,"fixed_files":[],"fix_blacklist":{}}'
OUT=$(save_sync_marker "onedrive:src" "openlist:dst" "taskD" 2>&1); RC=$?
[ "$RC" -eq 0 ] && ok "D6a 缺口 0 ⇒ 正常写 marker" || bad "D6a: rc=$RC"
jq -e '.last_success != null and (has("marker_completion_basis") | not)' "$MARKER_FILE" >/dev/null 2>&1 \
  && ok "D6b 正常 marker 不带 marker_completion_basis 字段" || bad "D6b: $(jq -c '{ls:.last_success,b:.marker_completion_basis}' "$MARKER_FILE" 2>/dev/null)"

echo "----------"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
