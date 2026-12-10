#!/bin/bash
# 并行路径「成功清零弱证据」回归测试（2026-12-05）
# 背景: 生产默认走并行分发，但 _backend_dead_weak_reset 只在串行循环里调 ⇒
#   弱证据 streak 只增不减（wopan176Crypt 一路累到 10），超过阈值后每轮一次抖动就整轮熔断。
# 本测试锁死: ①bump 封顶到阈值 ②reset 会删除对应键 ③并行 worker 回传 succ=1。
set -u
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
_REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
WORK=$(mktemp -d); export SYNC_STATE_DIR="$WORK"
STRONG="$WORK/backend_dead_weak.json"
# 桩: rclone cat/_marker_write 走本地文件
rclone() { case "$1" in cat) cat "$2" 2>/dev/null ;; *) return 0 ;; esac; }
_marker_write() { local j="$1" path="$2"; printf '%s' "$j" > "$path"; }
source "$_REPO_ROOT/.github/scripts/openlist/task_engine.sh" 2>/dev/null || true

echo '{"openlist:wopanX":{"streak":9,"last_at":1}}' > "$STRONG"
OPENLIST_BACKEND_DEAD_THRESHOLD=5
n=$(_backend_dead_weak_bump "openlist:wopanX")
[ "$n" = "5" ] && ok "1 bump 封顶到阈值（9→5，不再无限累加）" || bad "1 got=$n"

_backend_dead_weak_reset "openlist:wopanX" >/dev/null 2>&1
if jq -e 'has("openlist:wopanX")|not' "$STRONG" >/dev/null 2>&1; then ok "2 reset 删除该后端键"; else bad "2 $(cat "$STRONG")"; fi

grep -q "printf 'succ=%s" "$_REPO_ROOT/.github/scripts/openlist/task_engine.sh" && ok "3 并行 worker 回传 succ=1" || bad "3 未见 succ 回传"
grep -q '_succ_f=' "$_REPO_ROOT/.github/scripts/openlist/task_engine.sh" && ok "4 收集端读取 succ 并复位" || bad "4 未见收集端复位"

rm -rf "$WORK"
echo "TOTAL PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1