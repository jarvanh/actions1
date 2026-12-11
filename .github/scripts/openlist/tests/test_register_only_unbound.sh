#!/bin/bash
# set -u 下仅注册模式（TASK_REGISTER_ONLY=1、未设置 TASK_PREVIEW_ONLY）必须不崩。
# 回归: run 48278553901/48281326712/48283701849/48285981743 均在 sync_task 的
#   [ -n "$TASK_PREVIEW_ONLY" ] 处触发 unbound variable，1/16 注册阶段就退出，
#   本轮零产出；修复为 ${TASK_PREVIEW_ONLY:-}。
set -u
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

_REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
SRC="$_REPO_ROOT/.github/scripts/openlist/task_engine.sh"

source "$_REPO_ROOT/.github/scripts/openlist/utils.sh"
source "$_REPO_ROOT/.github/scripts/openlist/rclone_query.sh"
source "$_REPO_ROOT/.github/scripts/openlist/sync_marker.sh"
source "$_REPO_ROOT/.github/scripts/openlist/task_preview.sh"

# 纯 mock；只验证不触发未绑定变量，不做真实 rclone/telegram。
rclone() { return 0; }
timeout() { shift; "$@"; }
sleep() { :; }
_LP=/tmp/te_unbound_lp; : > "$_LP"
log_progress() { printf '%s\n' "$*" >> "$_LP"; }
progress_scope_init() { :; }
progress_update() { :; }
progress_reload() { :; }
save_sync_marker() { :; }
check_sync_marker() { :; }
RCLONE_SYNC_TASK_FLAGS=()
SYNC_FAILED=0; SYNC_SKIPPED=0; SYNC_PARTIAL=0; SYNC_TRANSFERRED_BYTES=0
GLOBAL_FIXED_FILES_JSON=''
export -f rclone timeout sleep log_progress progress_scope_init progress_update progress_reload save_sync_marker check_sync_marker >/dev/null 2>&1 || true

# 只 source + syntax check 不够: 用静态断言锁住默认值形态（避免测试环境差异漏检）。
if grep -Fq '[ -n "${TASK_PREVIEW_ONLY:-}" ] || [ "${TASK_REGISTER_ONLY:-0}" = "1" ]' "$SRC"; then
  ok "TASK_PREVIEW_ONLY 在 set -u 路径有默认值"
else
  bad "TASK_PREVIEW_ONLY 仍可能未绑定"
fi

# 最小行为对照: 裸变量在 set -u 下确实炸；带默认值不炸。
set +e
v=$(bash -c 'set -u; echo "$TASK_PREVIEW_ONLY"' 2>&1); bare_rc=$?
set -e
[ "$bare_rc" -ne 0 ] && ok "裸变量对照: set -u 下非零退出" || bad "裸变量对照意外成功"
v=$(bash -c 'set -u; echo "${TASK_PREVIEW_ONLY:-}"' 2>&1); safe_rc=$?
[ "$safe_rc" -eq 0 ] && ok "默认值对照: set -u 下安全" || bad "默认值对照失败"

echo "TOTAL PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
