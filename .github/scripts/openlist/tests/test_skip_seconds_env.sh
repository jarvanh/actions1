#!/bin/bash
# SYNC_SKIP_SECONDS 可被环境变量覆盖（2026-12-05）
# 原实现无条件赋值 24h，使注释里写的「可被覆盖」失效；本测试锁死 env 优先语义。
set -u
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
_REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
out=$(SYNC_SKIP_SECONDS=21600 bash -c "source '$_REPO_ROOT/.github/scripts/openlist/sync_marker.sh' >/dev/null 2>&1; echo \$SYNC_SKIP_SECONDS" 2>/dev/null)
[ "$out" = "21600" ] && ok "1 env 覆盖生效（6h）" || bad "1 got=$out"
out2=$(bash -c "unset SYNC_SKIP_SECONDS; source '$_REPO_ROOT/.github/scripts/openlist/sync_marker.sh' >/dev/null 2>&1; echo \$SYNC_SKIP_SECONDS" 2>/dev/null)
[ "$out2" = "86400" ] && ok "2 未设时默认 24h" || bad "2 got=$out2"
echo "TOTAL PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1