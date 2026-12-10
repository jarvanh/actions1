#!/usr/bin/env bash
# 停服汇总并发回归：每个停止分支必须在自身退出前同步落结果，汇合点再统一读取。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
SRC="$ROOT/.github/workflows/openclaw.yml"
HELPER="$ROOT/.github/scripts/openclaw/stop-summary.sh"
# 动态 fixture 直接调用生产 helper，避免测试和实现各维护一份逻辑。
source "$HELPER"
fail=0

require() {
  if grep -Fq "$1" "$SRC"; then
    echo "ok - $2"
  else
    echo "not ok - $2"
    fail=1
  fi
}

forbid() {
  if grep -Fq "$1" "$SRC"; then
    echo "not ok - $2"
    fail=1
  else
    echo "ok - $2"
  fi
}

require 'source "$GITHUB_WORKSPACE/.github/scripts/openclaw/stop-summary.sh"' \
  'workflow 加载公共停服汇总脚本'
require 'stop_summary_init' \
  '初始化本轮停服结果目录'
require 'stop_summary_record_ok workbuddy' \
  'workbuddy 结果同步写入独立文件'
require 'stop_summary_record_ok autoclaw' \
  'autoclaw 结果同步写入独立文件'
require 'stop_summary_record_ok zcode2api' \
  'zcode2api 结果同步写入独立文件'
require 'stop_summary_record_ok qingyan' \
  'qingyan 结果同步写入独立文件'
require 'stop_summary_collect_into' \
  '汇合点统一收集结果'
forbid '>> /tmp/openclaw-stop-ok.list' \
  '不存在未等待的共享清单追加写'

wait_line="$(grep -n 'for _sp in \$_stop_pids' "$SRC" | tail -1 | cut -d: -f1)"
summary_line="$(grep -n '_stop_list="\$STOP_OK_DIR/summary.list"' "$SRC" | tail -1 | cut -d: -f1)"
if [ -n "$wait_line" ] && [ -n "$summary_line" ] && [ "$wait_line" -lt "$summary_line" ]; then
  echo "ok - 汇总发生在所有停服分支 wait 之后"
else
  echo "not ok - 汇总没有明确发生在所有停服分支 wait 之后"
  fail=1
fi

bash -n "$HELPER"

# 动态 fixture：四个分支以不同延迟调用生产记录函数，汇合后仍得到完整且稳定的四项清单。
fixture="$(mktemp -d)"
trap 'rm -rf "$fixture"' EXIT
export STOP_SUMMARY_TMPDIR="$fixture"
# 固定 run id/attempt，测试目录可预测且不会碰 runner 的真实 /tmp。
stop_summary_init regression 1
pids=()
for spec in \
  'workbuddy:0.04:workbuddy-gateway:数据目录保持原状' \
  'autoclaw:0.01:autoclaw-proxy:数据目录保持原状' \
  'zcode2api:0.03:zcode2api:数据目录保持原状' \
  'qingyan:0.02:qingyan-proxy:运行目录保持原状'; do
  IFS=: read -r service delay name note <<< "$spec"
  (
    sleep "$delay"
    stop_summary_record_ok "$service" "$name" "$note"
  ) &
  pids+=("$!")
done
for pid in "${pids[@]}"; do
  wait "$pid"
done
summary="$fixture/summary.list"
stop_summary_collect_into "$summary"
if [ "$(grep -c . "$summary")" -eq 4 ]; then
  echo "ok - 并发 fixture 汇总得到 4 项"
else
  echo "not ok - 并发 fixture 汇总没有得到 4 项"
  fail=1
fi

expected=$(cat <<'EOF'
<code>workbuddy-gateway</code> · 数据目录保持原状
<code>autoclaw-proxy</code> · 数据目录保持原状
<code>zcode2api</code> · 数据目录保持原状
<code>qingyan-proxy</code> · 运行目录保持原状
EOF
)
if [ "$(cat "$summary")" = "$expected" ]; then
  echo "ok - 汇总条目顺序稳定"
else
  echo "not ok - 汇总条目顺序不稳定"
  fail=1
fi

echo "ok - stop-summary helper syntax"
echo "ok - stop-summary workflow assertions"
exit "$fail"
