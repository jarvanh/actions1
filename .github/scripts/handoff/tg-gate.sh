#!/usr/bin/env bash
# ── 交接继任轮 · Telegram 渠道闸门 ──
# 背景（2026-12-31 事故实测）：交接轮 OpenClaw 网关 T0+2~3min 先亮，但 AI 网关（20128）
# 要等旧轮最终归档/直取包复原（实测 T0+6~12min）→ 窗口期 Telegram 消息被立刻处理，
# 模型请求必 ECONNREFUSED，约 5min 后回复 "Couldn't connect to the AI service"。
# 对策：窗口期先关 Telegram 渠道（消息留在 Telegram 服务端排队，不会丢），
#      20128 就绪后自动打开（channels.* 热生效，无需重启网关）。
#
# 用法：
#   tg-gate.sh pause    关渠道 + 起后台等待器（20128 可用即恢复；等满上限也会恢复，绝不留关）
#   tg-gate.sh resume   立即恢复（幂等；Collect 步骤兜底调用）
set -uo pipefail

KEY="channels.telegram.enabled"
PROBE="${TG_GATE_PROBE_URL:-http://127.0.0.1:20128/healthz}"
WAIT_MAX="${TG_GATE_WAIT_MAX:-1800}"   # 等待上限（秒）
LOG="${TG_GATE_LOG:-/tmp/handoff-tg-gate.log}"

# 读当前值（openclaw config get 输出 true/false；失败输出空）
tg_get() {
  openclaw config get "$KEY" 2>/dev/null | tail -n 1 | tr -d '[:space:]'
}

tg_set() {  # $1 = true|false
  openclaw config set "$KEY" "$1" --strict-json >/dev/null 2>&1
}

probe_ready() {
  local code
  code="$(curl -s --connect-timeout 2 -o /dev/null -w '%{http_code}' "$PROBE" 2>/dev/null || true)"
  [ -n "$code" ] && [ "$code" != "000" ]
}

case "${1:-}" in
  resume)
    if [ "$(tg_get)" = "true" ]; then
      echo "[tg-gate] 渠道已开启，无需恢复"
    else
      tg_set true && echo "[tg-gate] Telegram 渠道已恢复 (enabled=true)"
    fi
    ;;
  pause)
    echo "[tg-gate] $(date '+%F %T') pause: 关 Telegram 渠道，等 20128 就绪"
    if [ "$(tg_get)" = "true" ]; then
      tg_set false && echo "[tg-gate] enabled=false 已写入"
    fi
    # 后台等待器：20128 可用立即恢复；到 WAIT_MAX 也恢复（绝不把渠道留在关闭态）
    setsid nohup bash "$0" _wait >>"$LOG" 2>&1 < /dev/null &
    disown 2>/dev/null || true
    echo "[tg-gate] 等待器已后台启动（pid $!，日志 $LOG）"
    ;;
  _wait)
    waited=0
    while [ "$waited" -lt "$WAIT_MAX" ]; do
      if probe_ready; then
        tg_set true && echo "[tg-gate] $(date '+%F %T') 20128 已就绪（等待 ${waited}s）→ Telegram 渠道恢复"
        exit 0
      fi
      sleep 5
      waited=$((waited + 5))
    done
    tg_set true && echo "[tg-gate] $(date '+%F %T') 等待 ${WAIT_MAX}s 超时 → 无条件恢复 Telegram 渠道"
    ;;
  *)
    echo "用法: $0 pause|resume" >&2
    exit 2
    ;;
esac
