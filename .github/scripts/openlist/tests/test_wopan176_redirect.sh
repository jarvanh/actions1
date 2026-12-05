#!/bin/bash
# WOPAN176_REDIRECT 回归测试（2026-12-05）
# 锁死: 未设时 7 对 dest 原样；设 1 时 7 对改到 wopan175/wopan176Crypt/*，其它 9 对不变。
set -u
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
_REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
export SYNC_STATE_DIR="$(mktemp -d)"
rclone() { echo '{}'; }; _marker_write() { :; }
source "$_REPO_ROOT/.github/scripts/openlist/task_engine.sh" 2>/dev/null || true
unset WOPAN176_REDIRECT
_apply_wopan176_redirect
c0=$(printf '%s\n' "${SYNC_TASK_REGISTRY[@]}" | grep -c 'openlist:wopan176Crypt/')
[ "$c0" = "7" ] && ok "1 未设时 7 对保持原样" || bad "1 got=$c0"
WOPAN176_REDIRECT=1; _apply_wopan176_redirect
c1=$(printf '%s\n' "${SYNC_TASK_REGISTRY[@]}" | grep -c 'openlist:wopan175/wopan176Crypt/')
[ "$c1" = "7" ] && ok "2 重定向后 7 对指向 wopan175" || bad "2 got=$c1"
c2=$(printf '%s\n' "${SYNC_TASK_REGISTRY[@]}" | grep -c 'openlist:wopan176Crypt/')
[ "$c2" = "0" ] && ok "3 旧路径清零" || bad "3 got=$c2"
c3=$(printf '%s\n' "${SYNC_TASK_REGISTRY[@]}" | grep -c 'openlist:baidupanCrypt/')
[ "$c3" = "2" ] && ok "4 其它后端不变" || bad "4 got=$c3"
rm -rf "$SYNC_STATE_DIR"
echo "TOTAL PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1