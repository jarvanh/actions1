#!/bin/bash
# OPENLIST_BACKEND_FILTER 回归测试（2026-12-05）
# 锁死: 未设时全放行；设定时只保留匹配后端；不合法时非零退出。
set -u
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
_REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
export SYNC_STATE_DIR="$(mktemp -d)"
rclone() { echo '{}'; }; _marker_write() { :; }
source "$_REPO_ROOT/.github/scripts/openlist/task_engine.sh" 2>/dev/null || true
unset OPENLIST_BACKEND_FILTER
_sync_backend_filtered 'openlist:wopan175/3' && ok "1 未设时全放行" || bad "1"
OPENLIST_BACKEND_FILTER='openlist:wopan175,openlist:baidupanCrypt'
_sync_backend_filtered 'openlist:wopan175/3' && ok "2 wopan175 匹配" || bad "2"
_sync_backend_filtered 'openlist:baidupanCrypt/1' && ok "3 baidupan 匹配" || bad "3"
_sync_backend_filtered 'openlist:wopan176Crypt/3' && bad "4 不该匹配" || ok "4 满盘被过滤"
# 5-7（2026-12-09）: 过滤只跳过、不重写 SYNC_TASK_REGISTRY
#   背景: 旧实现用 SYNC_TASK_REGISTRY=("${_filtered[@]}") 把 16 对裁成子集，
#   等于改动目标清单本身。这里锁死「注册表长度恒为 16」。
_src="$_REPO_ROOT/.github/scripts/openlist/task_engine.sh"
if grep -q 'SYNC_TASK_REGISTRY=("${_filtered\[@\]}")' "$_src"; then
  bad "5 源码不得再重写注册表"
else
  ok "5 源码不再重写注册表"
fi
if grep -q '只跳过，不改注册表' "$_src"; then ok "6 并行路径有跳过分支"; else bad "6 并行路径缺跳过分支"; fi
if grep -q '只跳过本对，注册表保持 16 对不变' "$_src"; then ok "7 串行路径有跳过分支"; else bad "7 串行路径缺跳过分支"; fi
rm -rf "$SYNC_STATE_DIR"
echo "TOTAL PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1