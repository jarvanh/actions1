#!/usr/bin/env bash
# 静态回归: 预览 workflow 的 rclone 并发参数必须有空值兜底。
# 背景 (run 48892439783, 2026-12-11): schedule 触发时 inputs.list_checkers 为空串,
#   OPENLIST_TRANSFERS 原样导出空值 → RCLONE_TRANSFERS="" → rclone CRITICAL
#   'Invalid value ... --transfers' → 9 对目标端列举失败 → 合计缺口被错误算成 0。
# 要求: env 层用 inputs.list_checkers || '2' 兜底; run 层用 :- 兜底, 空串不得进 rclone。
set -u
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
WF="$SCRIPT_DIR/../../../workflows/openlist-preview.yml"
fail=0
# ① env 层兜底
if grep -q "OPENLIST_CHECKERS: \${{ inputs.list_checkers || '2' }}" "$WF" && \
   grep -q "OPENLIST_TRANSFERS: \${{ inputs.list_checkers || '2' }}" "$WF"; then
  echo 'PASS: env 层 list_checkers 空值有 || 默认 2 兜底'
else
  echo 'FAIL: env 层缺 inputs.list_checkers 空值兜底'
  fail=1
fi
# ② run 层兜底
if grep -q 'RCLONE_TRANSFERS="${OPENLIST_TRANSFERS:-' "$WF"; then
  echo 'PASS: run 层 RCLONE_TRANSFERS 有 :- 空值兜底'
else
  echo 'FAIL: run 层 RCLONE_TRANSFERS 无 :- 兜底, 空串会进 rclone'
  fail=1
fi
# ③ 空串模拟: 复刻 schedule 场景, 确认兜底表达式产出 2
got=$(OPENLIST_TRANSFERS="" bash -c 'echo "${OPENLIST_TRANSFERS:-${OPENLIST_CHECKERS:-2}}"')
if [ "$got" = '2' ]; then
  echo 'PASS: 空串模拟输出 2'
else
  echo "FAIL: 空串模拟输出 '$got'"
  fail=1
fi
exit $fail
