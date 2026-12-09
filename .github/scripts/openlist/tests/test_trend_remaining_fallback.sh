#!/bin/bash
# 主指标回退回归（2026-12-09）
#
# 背景: 主同步默认 skip_preview=true（预览 ~36min/轮会阻塞同步），
#   主指标改由独立 workflow openlist-preview 定期产出并写 dropbox。
#   主轮读不到本地预览时必须回退读那份结果，否则 remaining 恒为 null
#   （实测 12-08 起 5 轮皆 null）。
#
# 锁死三条:
#   · 本地无预览 + dropbox 有结果  -> 用 dropbox 的合计
#   · 本地无预览 + dropbox 无结果  -> 记 unknown（不能写 0，0 会伪装成"剩余清零"）
#   · dropbox 结果损坏            -> 同样 unknown，不得当成 0
set -u
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

_REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
REMAIN="/tmp/ol_trend_remaining.txt"

# stub: rclone cat <remote> 返回 $FAKE_JSON
FAKE_JSON=""
rclone() {
  case "$1" in
    cat) [ -n "$FAKE_JSON" ] && printf '%s' "$FAKE_JSON" && return 0; return 1 ;;
    *) return 0 ;;
  esac
}
source "$_REPO_ROOT/.github/scripts/openlist/sync_trend.sh" 2>/dev/null || true

# ---- 1: dropbox 有结果 → 用合计 ----
FAKE_JSON='{"ts":"2026-12-09T00:00:00Z","pairs":[{"backend":"a","pending_bytes":100},{"backend":"b","pending_bytes":200}]}'
rm -f "$REMAIN"
unset PREVIEW_PENDING_MAP 2>/dev/null || true
declare -A PREVIEW_PENDING_MAP=()
PREVIEW_FAIL_SRC_PAIRS=0
trend_capture_remaining >/dev/null 2>&1
_v=$(head -1 "$REMAIN" 2>/dev/null)
[ "$_v" = "300" ] && ok "1 回退取 dropbox 合计 300" || bad "1 期望 300，实际 '$_v'"

# ---- 2: dropbox 无结果 → unknown ----
FAKE_JSON=""
rm -f "$REMAIN"
declare -A PREVIEW_PENDING_MAP=()
trend_capture_remaining >/dev/null 2>&1
_v=$(head -1 "$REMAIN" 2>/dev/null)
[ "$_v" = "unknown" ] && ok "2 无结果记 unknown（不写 0）" || bad "2 期望 unknown，实际 '$_v'"

# ---- 3: 结果损坏 → unknown ----
FAKE_JSON='{"pairs":[{"pending_bytes":"abc"}]}'
rm -f "$REMAIN"
declare -A PREVIEW_PENDING_MAP=()
trend_capture_remaining >/dev/null 2>&1
_v=$(head -1 "$REMAIN" 2>/dev/null)
[ "$_v" = "unknown" ] && ok "3 损坏结果记 unknown" || bad "3 期望 unknown，实际 '$_v'"

rm -f "$REMAIN"
echo "TOTAL PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
