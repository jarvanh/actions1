#!/bin/bash
# 切分保留源件（OPENLIST_SPLIT_KEEP_SOURCE）回归测试（2026-12-04）
# 背景: split_on_sync_failure 的分片上传成功后会 rclone deletefile 删除**源端原件**
#   （file_split.sh 视频/非视频两处调用点）。「绝对不能修改源端」的场景需要
#   只切分上传、不删源。本测试锁死: ①默认行为不变（仍删）②开启后不删且返回 2。
set -u
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
_REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
source "$_REPO_ROOT/.github/scripts/openlist/utils.sh" 2>/dev/null
source "$_REPO_ROOT/.github/scripts/openlist/file_split.sh" 2>/dev/null
DELCALLS=$(mktemp); LOG=$(mktemp)
rclone() { echo "$*" >> "$DELCALLS"; return 0; }

: > "$DELCALLS"
unset OPENLIST_SPLIT_KEEP_SOURCE
_delete_original_file "onedrive:x/a.mp4" "$LOG" "original"; rc=$?
[ "$rc" -eq 0 ] && ok "1 默认（未设开关）返回 0" || bad "1 rc=$rc"
grep -q "deletefile onedrive:x/a.mp4" "$DELCALLS" && ok "2 默认确实调用 rclone deletefile（历史行为不变）" || bad "2 未调用: $(cat "$DELCALLS")"

: > "$DELCALLS"
export OPENLIST_SPLIT_KEEP_SOURCE=1
_delete_original_file "onedrive:x/b.mp4" "$LOG" "original"; rc=$?
[ "$rc" -eq 2 ] && ok "3 开启后返回 2（保留，非失败）" || bad "3 rc=$rc"
[ ! -s "$DELCALLS" ] && ok "4 开启后不调用 rclone deletefile（源端未被改动）" || bad "4 仍在删: $(cat "$DELCALLS")"
grep -q "保留源端原件" "$LOG" && ok "5 日志留痕「保留源端原件」" || bad "5 日志无留痕"

unset OPENLIST_SPLIT_KEEP_SOURCE
export OPENLIST_SPLIT_KEEP_SOURCE=true
: > "$DELCALLS"
_delete_original_file "onedrive:x/c.bin" "$LOG" "original binary"; rc=$?
[ "$rc" -eq 2 ] && [ ! -s "$DELCALLS" ] && ok "6 true 同样生效" || bad "6 rc=$rc calls=$(cat "$DELCALLS")"

export OPENLIST_SPLIT_KEEP_SOURCE=0
: > "$DELCALLS"
_delete_original_file "onedrive:x/d.bin" "$LOG" "original binary"; rc=$?
[ "$rc" -eq 0 ] && grep -q "deletefile onedrive:x/d.bin" "$DELCALLS" && ok "7 =0 走删除（显式关闭）" || bad "7 rc=$rc"

rm -f "$DELCALLS" "$LOG"
echo "TOTAL PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1