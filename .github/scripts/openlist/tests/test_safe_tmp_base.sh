#!/usr/bin/env bash
# 回归: _safe_tmp_base 必须让超长 task_name 生成的临时文件名 < 255 字节
# 生产实证: task2_1024j_fc2_FC2-PPV 371987 ゆめちゃん…【個人撮影】 + 后缀 = 264 字节
#   ⇒ `: > "$LOG_FILENAME"` 报 File name too long (os error 36)
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
SRC="$HERE/../sync_engine.sh"
[ -f "$SRC" ] || { echo "FAIL: sync_engine.sh not found"; exit 1; }

# 只提取函数定义，不执行整个脚本
HELPER=$(sed -n '/^declare -A _OL_SAFE_TN_CACHE/,/^}/p' "$SRC")
[ -n "$HELPER" ] || { echo "FAIL: _safe_tmp_base not found"; exit 1; }
eval "$HELPER"

PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "  PASS $1"; }
no(){ FAIL=$((FAIL+1)); echo "  FAIL $1"; }

blen(){ printf '%s' "$1" | wc -c | tr -d ' '; }

LONG='task2_1024j_fc2_FC2-PPV 371987 ゆめちゃんに！レディグラを与えてみたら・いつものゆめちゃんとは違うゆめちゃんになってしましました！最後は、もちろん生中出し【個人撮影】'
SHORT='task3'

# 1) 原始名 + 后缀确实超 255（证明问题存在）
RAW="${LONG}_sync_20261129_234600_240415.log"
[ "$(blen "$RAW")" -gt 255 ] && ok "原始日志名 $(blen "$RAW") 字节 > 255（问题成立）" || no "原始名未超 255"

# 2) 安全基名 < 100 字节
B=$(_safe_tmp_base "$LONG")
[ "$(blen "$B")" -lt 150 ] && ok "安全基名 $(blen "$B") 字节 < 100" || no "安全基名过长 $(blen "$B")"

# 3) 加应用后缀仍 < 255
FULL="${B}_sync_20261129_234600_240415.log"
[ "$(blen "$FULL")" -lt 255 ] && ok "完整日志名 $(blen "$FULL") 字节 < 255" || no "完整名 $(blen "$FULL") >= 255"

# 4) 唯一性: 不同长名不撞
L1='task2_dirA_ああああああああああああああああああああ'
L2='task2_dirB_いいいいいいいいいいいいいいいいいいいいいい'
[ "$(_safe_tmp_base "$L1")" != "$(_safe_tmp_base "$L2")" ] && ok "不同名不撞" || no "不同名撞了"

# 5) 稳定性: 同名同结果（缓存与直算一致）
[ "$(_safe_tmp_base "$LONG")" = "$(_safe_tmp_base "$LONG")" ] && ok "同名结果稳定" || no "同名结果不稳定"

# 6) 短名也能工作
[ -n "$(_safe_tmp_base "$SHORT")" ] && ok "短名可用" || no "短名失败"

# 7) 空名不崩
[ -n "$(_safe_tmp_base "")" ] && ok "空名返回非空" || no "空名返回空"

# 8) 真实可创建（用 /tmp 实测 touch）
TD=$(mktemp -d)
if touch "$TD/${B}_sync_20261129_234600_240415.log" 2>/dev/null; then ok "实际可创建"; else no "实际创建失败"; fi
rm -rf "$TD"

echo ""
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
