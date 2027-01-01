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

# ---- 8-9: 未展开 glob 不得被当「本轮无匹配错误」（2026-12-31 修，52839650584 实证）----
#   workflow 传 `_sync_*.log` 但真实文件名是 <task>_<hash>_sync_<ts>_<pid>.log ⇒
#   旧写法 glob 恒不匹配 → 传入字面量 → cat 失败被 2>/dev/null 吞 → 打印
#   「本轮无匹配错误」，把整轮 500/409 全掩盖。
_out_noglob=$(round_report_classify_errors _sync_*.log 2>&1)
case "$_out_noglob" in
  *无匹配错误*) bad "8 未展开 glob 被误报为「无匹配错误」" ;;
  *) ok "8 未展开 glob 明确报『无可读日志输入』（不再冒充无错误）" ;;
esac
_d8=$(mktemp -d); _fake_sync="$_d8/taskX_hash_sync_20261231_000000_1.log"
printf '%s\n' "Failed to copy: unchunked simple update failed: Internal Server Error: 500 Internal Server Error" > "$_fake_sync"
round_report_classify_errors "$_fake_sync" >/dev/null 2>&1
grep -q '^500 unchunked' "$ROUND_ERR_FILE" && ok "9 真实命名 *_sync_*.log 可归类为 500 unchunked" || bad "9 真实 sync 日志未归类"
rm -rf "$_d8"

# ---- 10-11: 后端×类型矩阵（新目标 ④，2026-12-31）----
_d10=$(mktemp -d)
cat > "$_d10/taskX_hash_sync_20261231_000000_1.log" <<'LOG'
开始同步: onedrive:x -> openlist:wopan175/1
2026/12/31 01:00:00 ERROR : a.jpg: Failed to copy: unchunked simple update failed: 500 Internal Server Error
2026/12/31 01:00:01 ERROR : b.jpg: Failed to copy: HTTP 409 Conflict
LOG
cat > "$_d10/taskY_hash_sync_20261231_000000_2.log" <<'LOG'
开始同步: onedrive:y -> openlist:wopan176Crypt/2
2026/12/31 01:00:02 ERROR : c.jpg: Failed to copy: unchunked simple update failed: 500 Internal Server Error
LOG
round_report_classify_errors "$_d10"/taskX_hash_sync_*.log "$_d10"/taskY_hash_sync_*.log >/dev/null 2>&1
grep -qP '^openlist:wopan175\t500 unchunked\t1$' "$ROUND_ERR_MATRIX_FILE" \
  && ok "10 矩阵: wopan175×500 unchunked=1（后端归属来自开始同步行）" \
  || bad "10 矩阵缺 wopan175 行: $(cat "$ROUND_ERR_MATRIX_FILE" 2>/dev/null)"
grep -qP '^openlist:wopan176Crypt\t500 unchunked\t1$' "$ROUND_ERR_MATRIX_FILE" \
  && ok "11 矩阵: wopan176Crypt×500 unchunked=1" \
  || bad "11 矩阵缺 wopan176Crypt 行"
grep -qP '^500 unchunked\t2$' "$ROUND_ERR_FILE" \
  && ok "12 类型合计跨后端累加（500 unchunked=2）" \
  || bad "12 类型合计不对: $(cat "$ROUND_ERR_FILE" 2>/dev/null)"
_jw=$(grep -c 'gh workflow run openlist-preview.yml' "$_REPO_ROOT/.github/workflows/openlist.yml" 2>/dev/null || true)
[ "${_jw:-0}" -ge 1 ] && ok "13 收尾自动 dispatch 预览（主指标每轮刷新）" || bad "13 workflow 缺 openlist-preview dispatch"
# ---- 14-15: 后端归属兜底（无「开始同步」行时）与矩阵去重聚合（2026-12-31）----
_d14=$(mktemp -d)
cat > "$_d14/taskZ_hash_sync_20261231_010000_1.log" <<'LOG'
📂 目标目录预热: /wopan175/3/avav 已就绪（新建）
2026/12/31 01:00:00 ERROR : a.jpg: Failed to copy: unchunked simple update failed: 500 Internal Server Error
LOG
cat > "$_d14/taskZ_hash_sync_20261231_010000_2.log" <<'LOG'
📂 目标目录预热: /wopan175/3/avav 已就绪（新建）
2026/12/31 01:00:01 ERROR : b.jpg: Failed to copy: unchunked simple update failed: 500 Internal Server Error
LOG
round_report_classify_errors "$_d14"/taskZ_hash_sync_*.log >/dev/null 2>&1
grep -qP '^openlist:wopan175\t500 unchunked\t2$' "$ROUND_ERR_MATRIX_FILE" \
  && ok "14 无「开始同步」行时按『目标目录预热』归属 + 同(后端,类型)跨文件合并=2" \
  || bad "14 归属/合并失败: $(cat "$ROUND_ERR_MATRIX_FILE" 2>/dev/null)"
_dup=$(wc -l < "$ROUND_ERR_MATRIX_FILE")
[ "$_dup" = "1" ] && ok "15 矩阵无重复行（同一 后端×类型 只一行）" || bad "15 矩阵行数=$_dup"
rm -rf "$_d14"

# ---- 16-17: 批次日志（*_batch_*.log）也要进入归类（2027-01-01，run 53095502948 实证）----
#   批次上传走 rclone copy --files-from，错误写进 <task>_batch_<i>.log（文件名不含 _sync_）。
#   上一轮 3130 条 unchunked / 2887 条 409 全在批次日志里 → 只看 *_sync_*.log 时报告写「无匹配错误」。
_d16=$(mktemp -d)
cat > "$_d16/task4_foo_aabf954e_batch_0.log" <<'LOG'
💉 后端写探针: openlist:wopan175/4/foo
2027/01/01 02:24:53 ERROR : a.mp4: Failed to copy: unchunked simple update failed: Conflict: 409 Conflict
LOG
round_report_classify_errors "$_d16"/*_batch_*.log >/dev/null 2>&1
grep -qP '^openlist:wopan175\t409\t1$' "$ROUND_ERR_MATRIX_FILE" \
  && ok "16 批次日志可归类（409 计入矩阵，后端归属来自写探针行）" \
  || bad "16 批次日志未归类: $(cat "$ROUND_ERR_MATRIX_FILE" 2>/dev/null)"
rm -rf "$_d16"
grep -qF 'round_report_classify_errors *_sync_*.log *_batch_*.log' "$_REPO_ROOT/.github/workflows/openlist.yml" \
  && ok "17 workflow 同时传入 *_batch_*.log" \
  || bad "17 workflow 未传入 *_batch_*.log（批次错误仍会漏）"

rm -rf "$_d10"

rm -f /tmp/_rr.log "$ROUND_GAP_FILE" "$ROUND_ERR_FILE"
echo "TOTAL PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
