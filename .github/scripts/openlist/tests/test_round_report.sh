#!/bin/bash
# 每轮必报 5 项 — 采集与归类回归（2026-12-09）
#
# 锁死三条:
#   · 缺口按**后端根**聚合（同一后端多个同步对要合并，不能各报一行）
#   · unknown 不计入缺口（预览没拿到数时不能当 0，否则显示"剩余清零"假信号）
#   · 错误归类**顺序敏感**: 500 unchunked 必须先于 5xx 判定，否则被吞
set -u
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

_REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
source "$_REPO_ROOT/.github/scripts/openlist/sync_round_report.sh"

# ---- 1-2: 缺口按后端聚合 + unknown 排除 ----
declare -A PREVIEW_PENDING_MAP=(
  ["t0|openlist:wopan176Crypt/0"]="1000 1"
  ["t1|openlist:wopan176Crypt/1"]="2000 2"
  ["t2|openlist:wopan175/0"]="unknown 0"
)
declare -A PREVIEW_DEST_TOTAL_MAP=(
  ["t0|openlist:wopan176Crypt/0"]="500 5"
)
round_report_capture >/dev/null 2>&1

_wp=$(awk -F'\t' '$1=="openlist:wopan176Crypt"{print $2}' "$ROUND_GAP_FILE")
[ "$_wp" = "3000" ] && ok "1 同后端两个同步对合并为 3000" || bad "1 期望 3000，实际 $_wp"

_al=$(awk -F'\t' '$1=="openlist:wopan175"{print $2}' "$ROUND_GAP_FILE")
[ -z "$_al" ] && ok "2 unknown 不计入缺口（该后端整行不出现）" || bad "2 unknown 应被排除，实际 $_al"

_dest=$(awk -F'\t' '$1=="openlist:wopan176Crypt"{print $4}' "$ROUND_GAP_FILE")
[ "$_dest" = "500" ] && ok "3 目标端现有量单独一列" || bad "3 期望 500，实际 $_dest"

# ---- 4-5: 错误归类顺序 ----
printf '%s\n' "Failed to copy: unchunked simple update failed: 500 Internal Server Error" > /tmp/_rr.log
printf '%s\n' "HTTP 409 Conflict" >> /tmp/_rr.log
printf '%s\n' "rsp_code 1001" >> /tmp/_rr.log
printf '%s\n' "HTTP 502 Bad Gateway" >> /tmp/_rr.log
round_report_classify_errors /tmp/_rr.log >/dev/null 2>&1

grep -q '^500 unchunked' "$ROUND_ERR_FILE" && ok "4 unchunked 单独归类、未被并入 5xx" || bad "4 unchunked 归类失败"
grep -q '^5xx' "$ROUND_ERR_FILE" && ok "5 真 5xx 仍归 5xx" || bad "5 5xx 归类失败"

rm -f /tmp/_rr.log "$ROUND_GAP_FILE" "$ROUND_ERR_FILE"
echo "TOTAL PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
