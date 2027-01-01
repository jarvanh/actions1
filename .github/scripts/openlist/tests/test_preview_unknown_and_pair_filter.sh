#!/bin/bash
# ===== 预览 unknown 口径 + 同步对过滤（2027-01-01 加）=====
#
# 背景（run 53136562906 / 53126848881 预览日志）:
#   1) 目标端列举失败（900s 超时）的对被「按目标端为空估算（全量待同步）」，
#      等于把已有数据的盘当空盘:
#        wopan175/2 924.90 GiB · wopan175/3 788.15 GiB · aliyundriveCrypt/backup 45.52 GiB
#      → 主指标「合计未同步」7.370 TiB 里 1.72 TiB 是虚增，实际可比对只有 5.653 TiB。
#      目标口径要求 unknown 单列、不参与比较。
#   2) preview_task 输入（如 wopan175/5）只 export 了 FORCE_SYNC_TASK（那是「绕过
#      标记检查」，不是过滤同步对）⇒ 过滤预览实际跑了全量 16 对、耗时 2h。
#
# 锁死:
#   T1 目标端列举失败 → PREVIEW_FAIL_DST_PAIRS 自增
#   T2 任一端失败 → PREVIEW_PENDING_MAP 记 unknown（非数字）
#   T3 预览 JSON 带 unknown_pairs / comparable_pairs
#   T4 workflow 把 PREVIEW_TASK_FILTER 接到 OPENLIST_PAIR_FILTER
#   T5 _pair_filter_matches 行为（未设=全放行；dest 子串 / id 命中；不命中）
set -u
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

_REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
TP="$_REPO_ROOT/.github/scripts/openlist/task_preview.sh"
PV="$_REPO_ROOT/.github/workflows/openlist-preview.yml"

grep -q 'PREVIEW_FAIL_DST_PAIRS=\$((PREVIEW_FAIL_DST_PAIRS + 1))' "$TP" \
  && ok "T1 目标端列举失败计入 PREVIEW_FAIL_DST_PAIRS" \
  || bad "T1 缺 PREVIEW_FAIL_DST_PAIRS 自增"

grep -q 'if \[ "\$src_fail" -eq 1 \] || \[ "\$dst_fail" -eq 1 \]' "$TP" \
  && ok "T2 任一端失败都记 unknown" \
  || bad "T2 pending 口未把 dst_fail 记 unknown"

grep -q '目标端清单获取失败 (${dest_path})，按目标端为空估算' "$TP" \
  && bad "T2b 仍有旧的「按目标端为空估算」文案/逻辑" \
  || ok "T2b 旧文案已移除"

grep -q '"unknown_pairs":' "$PV" && grep -q '"comparable_pairs":' "$PV" \
  && ok "T3 预览 JSON 带 unknown_pairs/comparable_pairs" \
  || bad "T3 预览 JSON 缺 unknown 字段"

grep -q 'export OPENLIST_PAIR_FILTER="\${PREVIEW_TASK_FILTER}"' "$PV" \
  && ok "T4 workflow 接通 OPENLIST_PAIR_FILTER" \
  || bad "T4 workflow 没接 OPENLIST_PAIR_FILTER"

export SYNC_STATE_DIR="$(mktemp -d)"
rclone() { echo '{}'; }; _marker_write() { :; }
source "$_REPO_ROOT/.github/scripts/openlist/task_engine.sh" 2>/dev/null || true

unset OPENLIST_PAIR_FILTER
_pair_filter_matches 'task5-wopan175' 'openlist:wopan175/5' 'task5' \
  && ok "T5.1 未设过滤=全放行" || bad "T5.1"

OPENLIST_PAIR_FILTER='wopan175/5'
_pair_filter_matches 'task5-wopan175' 'openlist:wopan175/5' 'task5' \
  && ok "T5.2 dest 子串命中" || bad "T5.2"
_pair_filter_matches 'task5' 'openlist:wopan176Crypt/5' 'task5' \
  && bad "T5.3 dest 子串不该命中" || ok "T5.3 别的后端不被命中"

OPENLIST_PAIR_FILTER='task5-wopan175'
_pair_filter_matches 'task5-wopan175' 'openlist:wopan175/5' 'task5' \
  && ok "T5.4 id 命中" || bad "T5.4"
_pair_filter_matches 'task5' 'openlist:wopan176Crypt/5' 'task5' \
  && bad "T5.5 id 不该命中" || ok "T5.5 id 不误伤其它对"

rm -rf "$SYNC_STATE_DIR"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
