#!/bin/bash
# 并行批次游标推进：按「真正交回结果」推进，而非「派发过」
# 背景: _started 在派发瞬间置位，被硬顶放弃的 worker 也算启动过 ⇒ 全部派发后
#   _resume 恒回 start ⇒ 游标永远不动 ⇒ start 之后的对长期欠服务
#   （实测 wopan176Crypt/1 的 marker 15 天未更新，即该对从未被轮转到）。
set -u
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  OK $1"; }
bad(){ FAIL=$((FAIL+1)); echo "  NG $1"; }
if [ -z "${OL_DIR:-}" ]; then _here=$(cd "$(dirname "$0")" && pwd); OL_DIR="$_here/.."; fi
TE="$OL_DIR/task_engine.sh"

echo "=== 1: 存在 _pp_done_set 且声明 ==="
grep -qF 'declare -A _pp_done_set=()' "$TE" && ok "声明 _pp_done_set" || bad "未声明"

echo "=== 2: reap 交回结果时置位 ==="
grep -qF '_pp_done_set[$idx]=1' "$TE" && ok "交回时置位" || bad "未置位"

echo "=== 3: 游标推进改用 _pp_done_set ==="
blk=$(sed -n '/游标推进/,/^  if \[ "\$rotation_enabled" -eq 1 \]/p' "$TE")
echo "$blk" | grep -qF '${_pp_done_set[$idx]:-}' && ok "按未完成判定" || bad "未按未完成判定"
echo "$blk" | grep -vE '^[[:space:]]*#' | grep -qF '\${_started[' && bad "仍用 _started" || ok "不再用 _started"

echo "=== 4: 语义 —— 部分完成推进到第一个未完成 ==="
W=$(mktemp)
(
  n=6; start=3
  declare -A _pp_done_set=()
  _pp_done_set[3]=1; _pp_done_set[4]=1
  _resume=-1
  for ((_k = 0; _k < n; _k++)); do
    idx=$(( (start + _k) % n ))
    [ -z "${_pp_done_set[$idx]:-}" ] && { _resume=$idx; break; }
  done
  [ "$_resume" -lt 0 ] && _resume=$start
  echo "resume=$_resume"
) > "$W" 2>&1
grep -q "resume=5" "$W" && ok "推进到未完成的 5" || bad "$(cat "$W")"

echo "=== 5: 全部完成回到起点 ==="
(
  n=6; start=3
  declare -A _pp_done_set=()
  for i in 0 1 2 3 4 5; do _pp_done_set[$i]=1; done
  _resume=-1
  for ((_k = 0; _k < n; _k++)); do
    idx=$(( (start + _k) % n ))
    [ -z "${_pp_done_set[$idx]:-}" ] && { _resume=$idx; break; }
  done
  [ "$_resume" -lt 0 ] && _resume=$start
  echo "resume=$_resume"
) > "$W" 2>&1
grep -q "resume=3" "$W" && ok "全完成回起点 3" || bad "$(cat "$W")"

echo "=== 6: 零完成停在本对 ==="
(
  n=6; start=3
  declare -A _pp_done_set=()
  _resume=-1
  for ((_k = 0; _k < n; _k++)); do
    idx=$(( (start + _k) % n ))
    [ -z "${_pp_done_set[$idx]:-}" ] && { _resume=$idx; break; }
  done
  [ "$_resume" -lt 0 ] && _resume=$start
  echo "resume=$_resume"
) > "$W" 2>&1
grep -q "resume=3" "$W" && ok "零完成停 3" || bad "$(cat "$W")"

echo "=== 7: 关键回归 —— 旧逻辑的坏行为已消除 ==="
(
  n=16; start=13
  declare -A _started=() _pp_done_set=()
  # 模拟: 全部派发过(_started 全 1)，但只有 13,14 真正完成
  for i in $(seq 0 15); do _started[$i]=1; done
  _pp_done_set[13]=1; _pp_done_set[14]=1
  old=-1
  for ((_k = 0; _k < n; _k++)); do
    idx=$(( (start + _k) % n ))
    [ -z "${_started[$idx]:-}" ] && { old=$idx; break; }
  done
  [ "$old" -lt 0 ] && old=$start
  new=-1
  for ((_k = 0; _k < n; _k++)); do
    idx=$(( (start + _k) % n ))
    [ -z "${_pp_done_set[$idx]:-}" ] && { new=$idx; break; }
  done
  [ "$new" -lt 0 ] && new=$start
  echo "old=$old new=$new"
) > "$W" 2>&1
grep -q "old=13 new=15" "$W" && ok "旧逻辑回13(卡死) vs 新逻辑推进到15" || bad "$(cat "$W")"
rm -f "$W"

echo
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
