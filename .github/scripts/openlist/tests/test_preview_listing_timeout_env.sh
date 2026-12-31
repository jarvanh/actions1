#!/bin/bash
# ===== 锁定: 预览 workflow 的列举超时不能是 240s（2026-12-31 加）=====
#
# 现场（run 52839175049 预览日志）:
#   4 对（wopan175/2、wopan175/3、aliyundriveCrypt/backup、wopan176Crypt/backup）
#   每次预览都在 ~240s 处「目标端清单获取失败，按目标端为空估算（全量待同步）」:
#     wopan175/3: 21:05:00 开始刷新缓存 → 21:09:20 失败（≈260s，正好 240s 超时 + 退避）
#   后果: 待同步量被当全量、目标端现有量算「未知」→ 主指标「合计未同步字节」被抬高、
#         目标端现有合计漏计这 4 对，"传了不落地" 根本判不出来。
# 修法: openlist-preview.yml 注入 OPENLIST_PREVIEW_LISTING_TIMEOUT >= 600s（给了 900s）。
#
# 锁死:
#   T1 task_preview.sh 的 _get_listing_json 读的是 OPENLIST_PREVIEW_LISTING_TIMEOUT
#   T2 预览 workflow env 里设置了该变量，且值 >= 600s
set -u
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

_REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
TP="$_REPO_ROOT/.github/scripts/openlist/task_preview.sh"
PV="$_REPO_ROOT/.github/workflows/openlist-preview.yml"

grep -q 'OPENLIST_PREVIEW_LISTING_TIMEOUT:-240s' "$TP" \
  && ok "T1 _get_listing_json 读 OPENLIST_PREVIEW_LISTING_TIMEOUT" \
  || bad "T1 未读该变量"

_line=$(grep -E '^\s+OPENLIST_PREVIEW_LISTING_TIMEOUT:' "$PV" | head -1)
if [ -z "$_line" ]; then
  bad "T2 预览 workflow 未设置 OPENLIST_PREVIEW_LISTING_TIMEOUT"
else
  _v=$(printf '%s' "$_line" | sed -E 's/.*"([0-9]+)s".*/\1/')
  if [[ "$_v" =~ ^[0-9]+$ ]] && [ "$_v" -ge 600 ]; then
    ok "T2 预览 workflow 注入 ${_v}s（>=600s）"
  else
    bad "T2 预览 workflow 超时值过小: $_line"
  fi
fi

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
