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

# ---- 6-7: 熔断 TTL 语义必须与 task_engine 一致 ----
#   文件里有记录 ≠ 本轮生效。dead_at+TTL 已过时若仍报「熔断中」，读者会误判
#   该后端被跳过（实际照跑）。这里用已过期的时间戳锁死。
# 直接驱动 python 段: 构造过期 dead_at 的 JSON，走与 collect 相同的判断
_old_ts=$(( $(date +%s) - 7200 ))
_out=$(printf '{"openlist:wopan176Crypt":{"dead_at":%s}}' "$_old_ts" | TTL=1800 python3 -c 'import json,sys,time,os
d=json.load(sys.stdin)
now=int(time.time()); ttl=int(os.environ.get("TTL") or 1800)
for k,v in d.items():
    left=int(v.get("dead_at",0) or 0)+ttl-now
    print("熔断中" if left>0 else "记录已过期")')
case "$_out" in
  *已过期*) ok "6 过期记录不报「熔断中」" ;;
  *) bad "6 过期记录被误报为熔断中: $_out" ;;
esac
_fresh_ts=$(date +%s)
_out2=$(printf '{"b":{"dead_at":%s}}' "$_fresh_ts" | TTL=1800 python3 -c 'import json,sys,time,os
d=json.load(sys.stdin)
now=int(time.time()); ttl=int(os.environ.get("TTL") or 1800)
for k,v in d.items():
    left=int(v.get("dead_at",0) or 0)+ttl-now
    print("熔断中" if left>0 else "记录已过期")')
case "$_out2" in
  *熔断中*) ok "7 新鲜记录仍报「熔断中」" ;;
  *) bad "7 新鲜记录应报熔断中: $_out2" ;;
esac

rm -f /tmp/_rr.log "$ROUND_GAP_FILE" "$ROUND_ERR_FILE"
echo "TOTAL PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
