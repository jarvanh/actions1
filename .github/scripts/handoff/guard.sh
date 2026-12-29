#!/usr/bin/env bash
# cron 兜底轮自检（2026-11-10 Phase 1，2026-12-29 强化）。
# 背景：job 级单例并发组改为「serve 主轮独占 + 继任者专属组」后，存在一个
# 新窗口 —— 旧轮 job 结束、继任者已在 serving 的瞬间，组里排队中的 cron 轮
# 会拿到 runner。此刻它必须让位，否则与继任者双服（两个 VM 同时写同一份状态树）。
#
# 2026-12-29 修（run 52430333106 / 52427748390 / 52479218102 实测）：
# 旧判据「存在任意其他未完成 run」会误杀传统接力轮 —— 继任轮仍在启动段
# （base restore，Handoff takeover 尚未开始）却被当成 serving 主轮，旧轮传统
# 收尾触发的接力轮自我取消；随后继任轮因 old_run 已 archives_done 自我放弃
# → 37 分钟 / 23 分钟两次空窗。
# 判据 = 其他未完成 run 中，存在「已 serving 或正在交接数据」的实际步骤：
#   - Run OpenClaw / Run Cloudflared Tunnel：in_progress 或 completed+success
#   - Keep alive：in_progress（已稳定 serving 的主轮）
#   - Handoff takeover：in_progress（正在 rsync 接管，正在写状态树）
# 仅处于启动段、尚未进入接管的继任轮不占地，允许传统接力轮正常起服。
#
# 终极兜底（防「全链互相让位 → 零轮次」）：
# serving 主轮每 60s 刷新 dropbox:self-hosted/handoff/serving-heartbeat.json。
# 若 GitHub API 查询异常但心跳新鲜，或超过 HANDOFF_SERVING_GRACE_SEC（默认 900s）
# 没有新鲜心跳（说明现有轮都没在服务），则强制放行本轮，不允许自我取消。
# 让位方式 = 自我取消：run 级取消会让后续所有 `!cancelled()` 步骤跳过，
# 这是 GitHub Actions 里唯一能从一个 step 干净终止整个 job 的手段。
set -uo pipefail

_gh_timeout="${HANDOFF_GH_TIMEOUT_SEC:-15}"
case "$_gh_timeout" in ''|*[!0-9]*) _gh_timeout=15 ;; esac
_grace="${HANDOFF_SERVING_GRACE_SEC:-900}"
case "$_grace" in ''|*[!0-9]*) _grace=900 ;; esac
_cancel_wait="${HANDOFF_GUARD_CANCEL_WAIT_SEC:-20}"
case "$_cancel_wait" in ''|*[!0-9]*) _cancel_wait=20 ;; esac

# 读 serving 心跳；返回 0=新鲜（grace 内）1=过期/缺失，并回显 run_id
_heartbeat() {
  local _json _ts _rid _now
  _json="$(timeout 20 rclone cat dropbox:self-hosted/handoff/serving-heartbeat.json 2>/dev/null || true)"
  [ -n "$_json" ] || return 1
  _ts="$(printf '%s' "$_json" | jq -r '.ts // empty' 2>/dev/null || true)"
  _rid="$(printf '%s' "$_json" | jq -r '.run_id // empty' 2>/dev/null || true)"
  case "$_ts" in ''|*[!0-9]*) return 1 ;; esac
  _now="$(date +%s)"
  printf '%s' "$_rid"
  [ $(( _now - _ts )) -le "$_grace" ]
}
_hb_run="$(_heartbeat || true)"
_hb_fresh=1; _heartbeat >/dev/null 2>&1 && _hb_fresh=0

_yield() {
  echo "🛑 [handoff-guard] 检测到 run $1 已 serving / 正在交接 —— 本轮 cron 兜底让位"
  # 2026-11-11：落标记 —— 收尾步骤是 `if: always()`，取消状态照样会跑，
  # 于是会在一台从未部署任何服务的 VM 上执行最终归档，四个对象全「未初始化」
  # 并刷三条失败告警（run 42950865534 实测）。标记让收尾静默跳过。
  # 2026-12-30：标记带本轮 run id + 时间戳。收尾侧只认「本轮亲手写的标记」，
  # 防止 VM 上残留的他轮/陈旧标记（2026-12-29 52481501395 实测：serving 轮 /tmp
  # 被污染后收尾整段跳过，不交出、不归档、不触发 → 3 小时断线）。
  printf '%s %s\n' "${GITHUB_RUN_ID}" "$(date +%s)" > /tmp/openclaw-guard-declined
  timeout "${_gh_timeout}s" gh run cancel "${GITHUB_RUN_ID}" --repo "${GITHUB_REPOSITORY}" >/dev/null 2>&1 || true
  # 给取消传播留时间：若 20s 后仍没被取消，走 exit 1 兜底
  #（后续步骤多数带 !cancelled()，取消落地后照常跳过；个别 continue-on-error
  #  步骤即便抢跑，也只会在 ~20s 后随 job 死掉，无落盘副作用）
  sleep "$_cancel_wait"
  exit 1
}

if ! others="$(timeout "${_gh_timeout}s" gh run list --repo "${GITHUB_REPOSITORY}" \
  --workflow openclaw.yml --limit 100 \
  --json databaseId,status \
  --jq "[.[] | select(.databaseId != ${GITHUB_RUN_ID} and .status != \"completed\")] | .[].databaseId" 2>/dev/null)"; then
  if [ "$_hb_fresh" -eq 0 ]; then
    echo "⚠️ [handoff-guard] GitHub API 查询失败，但 serving 心跳新鲜（run ${_hb_run}）—— 保守让位"
    _yield "${_hb_run:-unknown}"
  fi
  echo "🚨 [handoff-guard] GitHub API 查询失败且无新鲜 serving 心跳 —— 强制放行本轮（防零轮次中断）"
  exit 0
fi

_serving_run=""
_api_error=0
while read -r _rid; do
  [ -n "$_rid" ] || continue
  case "$_rid" in ''|*[!0-9]*) continue ;; esac
  if ! _steps="$(timeout "${_gh_timeout}s" gh api \
    "repos/${GITHUB_REPOSITORY}/actions/runs/${_rid}/jobs" \
    --jq '.jobs[].steps[] | "\(.name)\t\(.status)\t\(.conclusion)"' 2>/dev/null)"; then
    # 步骤查询失败：有新鲜心跳说明别处还在服务，保守让位；否则强制放行防中断
    echo "⚠️ [handoff-guard] run ${_rid} 步骤查询失败"
    _api_error=1
    continue
  fi
  if printf '%s\n' "$_steps" | awk -F '\t' '
    ($1=="Run OpenClaw" || $1=="Run Cloudflared Tunnel") && ($2=="in_progress" || ($2=="completed" && $3=="success")) ||
    ($1=="Keep alive" && $2=="in_progress") ||
    ($1 ~ /^Handoff takeover/ && $2=="in_progress") { found=1 }
    END { exit !found }
  '; then
    _serving_run="$_rid"
    break
  fi
done <<< "$others"

if [ -n "$_serving_run" ]; then
  _yield "$_serving_run"
fi
if [ "$_api_error" -eq 1 ]; then
  if [ "$_hb_fresh" -eq 0 ]; then
    echo "⚠️ [handoff-guard] 部分步骤查询失败，但 serving 心跳新鲜（run ${_hb_run}）—— 保守让位"
    _yield "${_hb_run:-unknown}"
  fi
  echo "🚨 [handoff-guard] 部分步骤查询失败且无新鲜 serving 心跳 —— 强制放行本轮（防零轮次中断）"
  exit 0
fi
echo "✅ [handoff-guard] 无并存 serving/交接 run，本轮按常规启动"
