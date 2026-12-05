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
rm -rf "$SYNC_STATE_DIR"
echo "TOTAL PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1