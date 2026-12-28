#!/usr/bin/env bash
# ── 「整体上线」判据（2026-11-10，主人定：所有服务都能正常使用才算上线）──
# 只探本地端口（与生产实际入口一致），逐个探活，全部就绪才算整体上线：
#   18789 openclaw 网关 / 20128 AI 主网关（随生效后端） / 8318 workbuddy / 8319 zcode2api
#   8320 qingyan / 8322 autoclaw / 8790 qoder2api-hub / 8321 quota-board
# 用法: full-ready.sh [超时秒数，默认 600]
#       full-ready.sh --check        # 单次快照，不等待、不通知（看门狗用）
# 输出: 全部就绪时打印「★ 整体上线」，并给出相对旧轮停机时刻（old.json.cutoff_epoch）
#       的下线秒数；超时则打印未就绪清单（非零退出）。
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=protocol.sh
source "$here/protocol.sh"
# shellcheck source=../lib/run_elapsed.sh
[ -f "$here/../lib/run_elapsed.sh" ] && . "$here/../lib/run_elapsed.sh"

TIMEOUT=600
CHECK_ONLY=0
for a in "$@"; do
  case "$a" in
    --check) CHECK_ONLY=1 ;;
    ''|*[!0-9]*) ;;
    *) TIMEOUT="$a" ;;
  esac
done
P0=$(date +%s)
# 2026-12-28：报「本轮启动」必须用 job 起点（/proc/1 或 JOB_START_MARKER），
# 不能用 P0 —— P0 是脚本开始时刻，若 8 端口在首次探针前已齐，会报出「0.00 秒」。
_boot_elapsed() {
  if command -v run_elapsed_seconds >/dev/null 2>&1; then
    run_elapsed_seconds
  else
    echo $(( $(date +%s) - P0 ))
  fi
}
# 端口 → 服务名（顺序 = 依赖序，便于日志阅读）
PORTS="18789:openclaw 20128:ai-gateway 8318:workbuddy 8319:zcode2api 8320:qingyan 8322:autoclaw 8790:qoder2api 8321:quota-board"

port_up() { (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }

# 单轮探测：结果落 CHECK_MISSING / CHECK_UP / CHECK_TOTAL
probe_once() {
  CHECK_MISSING=""; CHECK_UP=0; CHECK_TOTAL=0
  for pair in $PORTS; do
    p="${pair%%:*}"; n="${pair#*:}"; CHECK_TOTAL=$((CHECK_TOTAL+1))
    if port_up "$p"; then CHECK_UP=$((CHECK_UP+1)); else CHECK_MISSING="$CHECK_MISSING $n($p)"; fi
  done
}

# 看门狗快照模式：只回答「此刻 8 个入口是否都在听」，不等待、不发通知。
# 这里端口是「服务真的可用」的唯一判据 —— 单元 active 但没在听（卡死/绑错）同样算故障，
# 这是 2026-11-11 qb 事件后补的：当时看板单元 active、公网入口却不存在。
if [ "$CHECK_ONLY" = 1 ]; then
  probe_once
  if [ -z "$CHECK_MISSING" ]; then
    echo "✅ 服务入口全就绪（${CHECK_UP}/${CHECK_TOTAL}）"
    exit 0
  fi
  echo "⚠️ 服务入口未就绪（${CHECK_UP}/${CHECK_TOTAL}）：${CHECK_MISSING}"
  exit 1
fi

while :; do
  probe_once
  missing="$CHECK_MISSING"; up="$CHECK_UP"; total="$CHECK_TOTAL"
  if [ -z "$missing" ]; then
    echo "✅ 全服务就绪（${up}/${total}）"
    if handoff_is_successor; then
      # 只有继任轮才读取 old.json 的停机基准。普通冷启动可能读到上一轮
      # 残留 cutoff；那不代表本轮发生过交接，不能发送「交接完成」通知。
      ref="$(handoff_get "$HANDOFF_OLD_REMOTE" '.cutoff_epoch')"
      [ -n "$ref" ] || ref="$(rclone cat "${HANDOFF_REMOTE_DIR}/timing.json" 2>/dev/null | jq -r '.stop_epoch // empty' 2>/dev/null || true)"
      case "${ref:-}" in ''|*[!0-9]*) ref=0 ;; esac
      if [ "$ref" -gt 0 ] 2>/dev/null; then
        _total=$(( $(date +%s) - ref ))
        echo "★ 整体上线：旧轮停机 → 全部服务可用 = ${_total}s"
        # 2026-11-11：单独报「AI 网关恢复」时刻（主网关起完的标记文件），
        # 与聊天入口分开 —— 主人要求两个指标都写明，别混成一个「上线」。
        _ai_ready=0
        if [ -f /tmp/ai-gateway-started ]; then
          _ai_ts=$(stat -c %Y /tmp/ai-gateway-started 2>/dev/null || echo 0)
          case "$_ai_ts" in ''|*[!0-9]*) _ai_ts=0 ;; esac
          [ "$_ai_ts" -gt "$ref" ] && _ai_ready=$(( _ai_ts - ref ))
        fi
        [ "$_ai_ready" -gt 0 ] && echo "★ AI 网关恢复：旧轮停机 → 主网关就绪 = ${_ai_ready}s"
        _ai="$(handoff_ai_source_label)"
        bash "$here/handoff-notify.sh" full "downtime=$_total" "ai=$_ai" "ai_ready=${_ai_ready}" \
          "run=${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID:-0}" || true
      else
        echo "★ 整体上线（无停机基准，单看本轮耗时 $(_boot_elapsed)s）"
      fi
    else
      _elapsed=$(_boot_elapsed)
      echo "★ 整体上线（普通启动，单看本轮耗时 ${_elapsed}s）"
      bash "$here/handoff-notify.sh" normal "elapsed=$_elapsed" \
        "ai=$(handoff_ai_source_label)" \
        "run=${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID:-0}" || true
    fi
    exit 0
  fi
  if [ $(( $(date +%s) - P0 )) -ge "$TIMEOUT" ]; then
    echo "⚠️ 整体上线超时（${TIMEOUT}s）：${up}/${total} 就绪，未就绪:${missing}"
    exit 1
  fi
  sleep 3
done
