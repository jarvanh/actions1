#!/usr/bin/env bash
# keep-alive 轮询钩子（每 15s 调一次）：旧轮侧的交接触发 + 继任者就绪看门狗。
# 用法: tick.sh <距死线剩余秒数>
# 幂等：触发/看门狗各只做一次（状态文件落 /tmp/openclaw-handoff/）。
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=protocol.sh
source "$here/protocol.sh"
handoff_init

# 总开关（仓库变量 OPENCLAW_HANDOFF=1 才启用；未设 → 纯传统路径）
if [ "${OPENCLAW_HANDOFF:-}" != "1" ]; then
  exit 0
fi

REMAIN="${1:-0}"
case "$REMAIN" in ''|*[!0-9]*) REMAIN=0 ;; esac
TRIGGER_AT=$(( ${HANDOFF_TRIGGER_BEFORE_MIN:-12} * 60 ))
READY_AT=$(( ${HANDOFF_READY_DEADLINE_MIN} * 60 ))
SID_FILE="$HANDOFF_STATE_DIR/successor-run-id"
ENABLED="$HANDOFF_STATE_DIR/enabled"
READY_OK="$HANDOFF_STATE_DIR/ready-ok"
DISPATCH_MARKER="$HANDOFF_STATE_DIR/dispatching"
DISPATCH_GIVEUP="$HANDOFF_STATE_DIR/dispatch-giveup"

# ── 手动交接开关（2026-11-11）──
# 用法：ssh runner@openclaw 'touch /tmp/openclaw-handoff-request'
# 语义 = 「不等 T-12min，立刻派发继任者；等它 ready 后立即交出」。
# 为什么不能一触即交：继任者要把基座恢复完（~10-12min）才能接流量，提前 cutover
# 只会在 cutover 的 5min 就绪等待里超时 → 退化成传统收尾（白停一次）。
# 与 /tmp/openclaw-restart-request 的区别：那个只提前收尾，不派发继任者。
FORCE_FILE="${HANDOFF_FORCE_FILE:-/tmp/openclaw-handoff-request}"
FORCE=0
if [ -f "$FORCE_FILE" ]; then FORCE=1; fi

# workflow_dispatch 成功但 run 列表暂时不可读时，保留 marker，后续 tick 只查找
# 已派发的 run，不重复派发继任者。
find_successor_run() {
  local t0="$1"
  local sid="" deadline
  deadline=$((t0 + 300))
  for _i in $(seq 1 30); do
    [ "$(date +%s)" -lt "$deadline" ] || break
    sid="$(handoff_gh run list --repo "${GITHUB_REPOSITORY}" --workflow openclaw.yml \
      --limit 100 --json databaseId,event,createdAt --jq \
      "[.[] | select(.event==\"workflow_dispatch\" and .databaseId != ${GITHUB_RUN_ID} and .createdAt >= \"$(date -u -d \"@${t0}\" '+%Y-%m-%dT%H:%M:%SZ')\")] | sort_by(.createdAt) | reverse | .[0].databaseId" 2>/dev/null | head -n 1 || true)"
    case "${sid:-}" in ''|*[!0-9]*) sid="" ;; *) printf '%s\n' "$sid"; return 0 ;; esac
    sleep 2
  done
  return 1
}

# ── 1. 触发继任者（T-12min 或手动请求，一次性）──
if [ ! -f "$SID_FILE" ] && [ ! -f "$DISPATCH_GIVEUP" ] && [ "$REMAIN" -gt 0 ] && { [ "$FORCE" = 1 ] || [ "$REMAIN" -le "$TRIGGER_AT" ]; }; then
  # 2026-12-03（主人拍板）：只传「偏好」，绝不传 pin。
  # 旧逻辑把上一轮 ACTIVE_BACKEND 当 ai_backend 传给继任轮，而 ai_backend 非 auto
  # 就是 pinned（不降级、不重试主用）——一次瞬时降级被永久继承，OmniRoute 再也
  # 不会被尝试（12-02 起连续多轮「CLIProxyAPI（pinned）」实锤）。现在继任轮恒走
  # auto 降级链；此值仅用于让继任轮在 OmniRoute 失败时优先回退到上一轮的后端。
  _backend="$(grep -E '^ACTIVE_BACKEND=' /tmp/active-ai-backend.env 2>/dev/null | tail -n 1 | cut -d= -f2- || true)"
  _backend="${_backend//[^a-z]/}"
  case "$_backend" in omniroute|clirelay|cliproxyapi) ;; *) _backend="" ;; esac
  # 一次性交接指定后端（2026-12-03 主人要求）：
  #   echo clirelay > /tmp/openclaw-ai-start-backend
  # 下次交接即从该后端起，并作为下一轮的粘性起点；文件用后即删。
  _req_file="${HANDOFF_AI_BACKEND_FILE:-/tmp/openclaw-ai-start-backend}"
  if [ -f "$_req_file" ]; then
    _req="$(tr -d '[:space:]' < "$_req_file" | tr 'A-Z' 'a-z')"
    case "$_req" in
      omniroute|clirelay|cliproxyapi)
        _backend="$_req"
        echo "[handoff-tick] 🎯 交接指定后端：${_backend}（来自 ${_req_file}）"
        rm -f "$_req_file"
        ;;
      *) echo "[handoff-tick] ⚠️ 忽略非法交接后端：${_req}" ;;
    esac
  fi
  if [ -s "$DISPATCH_MARKER" ]; then
    _t0="$(cat "$DISPATCH_MARKER" 2>/dev/null | tr -dc '0-9')"
    [ -n "${_t0:-}" ] || _t0="$(date +%s)"
    echo "[handoff-tick] ⏳ 已派发继任者，等待 GitHub 返回 run id（不重复派发）"
  else
    _t0=$(date +%s)
    printf '%s\n' "$_t0" > "$DISPATCH_MARKER"
    if ! handoff_gh workflow run openclaw.yml --repo "${GITHUB_REPOSITORY}" --ref "${GITHUB_REF_NAME:-main}" \
        -f handoff_of="$GITHUB_RUN_ID" -f preferred_backend="$_backend" 2>/dev/null; then
      # 请求超时不等于 GitHub 没有接受 dispatch；保留 marker，先查找已创建的
      # run，避免网络抖动导致重复派发两个继任者。
      echo "[handoff-tick] ⚠️ gh workflow run 返回失败/超时，保留 marker 继续查找已接受的 dispatch"
    fi
  fi
  if [ "$FORCE" = 1 ]; then
    echo "[handoff-tick] 🖐 手动交接请求：立即派发继任者（不等 T-${TRIGGER_AT}s，剩余 ${REMAIN}s）"
  else
    echo "[handoff-tick] T-${REMAIN}s：触发继任者（handoff_of=$GITHUB_RUN_ID preferred_backend=${_backend:-none}）"
  fi
  # 拿新 run id：workflow_dispatch 的 createdAt 晚于触发瞬间，marker 让重复 tick
  # 在 API 延迟期间只查找，不会再产生第二个继任者。
  if _sid="$(find_successor_run "$_t0")"; then
    if [ -n "$_sid" ]; then
      rm -f "$DISPATCH_MARKER"
      echo "$_sid" > "$SID_FILE"
      : > "$ENABLED"
      # 2026-11-17：把「已武装」写到 Dropbox，供额度看板显示交接状态
      #（看板在另一台 VM/浏览器里，读不到本机 /tmp）。manual 区分手动/自动。
      _manual_flag=0; [ "$FORCE" = 1 ] && _manual_flag=1
      _req_json="$(printf '{"protocol":1,"old_run":%s,"successor_run":%s,"manual":%s,"ts":%s}' \
        "${GITHUB_RUN_ID:-0}" "$_sid" "$_manual_flag" "$(date +%s)")"
      # 2026-11-17（主人要求：状态只能提前不能延迟）：
      # ① 本机 /tmp 一份 —— 看板与 tick 同机，零延迟可见（Dropbox 挂载 poll 有 ≤60s 滞后）
      # ② Dropbox 一份 —— 供跨机/重启后的看板读取
      printf '%s' "$_req_json" > "$HANDOFF_STATE_DIR/request.json" 2>/dev/null || true
      printf '%s' "$_req_json" | rclone rcat "${HANDOFF_REMOTE_DIR%/}/request.json" >/dev/null 2>&1 || true
      # 2026-11-11 修：手动交接**不等死线**（继任者 ready 就交出，实测 3 分钟），
      # 不能再给「距死线还剩多少分钟」——那会让人以为还能写 4 小时（实测误导）。
      if [ "$FORCE" = 1 ]; then
        bash "$here/handoff-notify.sh" prepare "old_run=$GITHUB_RUN_ID" "new_run=$_sid" "manual=1" || true
      else
        # 给绝对时刻（主人要求「有明确时间就能提前准备」）：预计交出 = 现在 + REMAIN
        _freeze_at="$(date -d "@$(( $(date +%s) + REMAIN ))" '+%H:%M' 2>/dev/null || true)"
        bash "$here/handoff-notify.sh" prepare "old_run=$GITHUB_RUN_ID" "new_run=$_sid" \
          "eta=$(( REMAIN / 60 ))" "freeze_at=$_freeze_at" || true
      fi
      echo "[handoff-tick] ✅ 交接已武装：继任者 run=$_sid（T-4min 前须 ready，否则被看门狗取消）"
      if [ "$FORCE" = 1 ]; then
        echo "[handoff-tick] 🖐 手动模式：等继任者 ready 后立即请求交出（不做 T-4min 取消）"
      fi
  else
    if [ "$(date +%s)" -ge $((_t0 + 300)) ]; then
      : > "$DISPATCH_GIVEUP"
      echo "[handoff-tick] ⚠️ 继任者已派发但 5min 内仍未出现在 run 列表，放弃交接并走传统收尾"
    else
      echo "[handoff-tick] ⏳ 继任者已派发但暂未出现在 run 列表，保留 marker 等下一次 tick"
    fi
    fi
  fi
fi

# ── 2. 继任者存活监控（已武装期间随时）──
if [ -f "$ENABLED" ] && [ -f "$SID_FILE" ]; then
  _sid="$(cat "$SID_FILE" 2>/dev/null | tr -dc '0-9')"
  if [ -n "$_sid" ] && [ ! -f "$READY_OK" ]; then
    _st="$(handoff_run_status "$_sid")"
    case "$_st" in
      completed|failure|cancelled)
        rm -f "$ENABLED"
        echo "[handoff-tick] ⚠️ 继任者 run=$_sid 已 $_st，交接解除武装 → 死线走传统收尾"
        ;;
    esac
  fi
fi

# ── 3. 就绪看门狗（T-4min，一次性）：没 ready 就取消继任者，保住传统收尾的时长预算 ──
# 手动模式下不需要额外豁免：本条只在 REMAIN ≤ T-4min 时才可能触发，
# 手动交接正常会在 ready 后立刻交出、根本走不到这里；万一继任者卡住，
# 这条反而正是兜底（到死线前 4 分钟仍未 ready → 取消它，走传统收尾）。
if [ -f "$ENABLED" ] && [ -f "$SID_FILE" ] && [ ! -f "$READY_OK" ] && [ "$REMAIN" -gt 0 ] && [ "$REMAIN" -le "$READY_AT" ]; then
  _sid="$(cat "$SID_FILE" 2>/dev/null | tr -dc '0-9')"
  _st="$(handoff_new_state "$_sid")"
  case "$_st" in
    ready|rsync_started|rsync_done|serving)
      : > "$READY_OK"
      echo "[handoff-tick] ✅ 继任者就绪（state=$_st），交接继续"
      ;;
    *)
      handoff_gh run cancel "$_sid" --repo "${GITHUB_REPOSITORY}" >/dev/null 2>&1 || true
      rm -f "$ENABLED"
      echo "[handoff-tick] ⛔ 继任者 T-4min 未就绪（state=${_st:-<无标记>}），已取消 → 死线走传统收尾"
      ;;
  esac
fi

# ── 4. 手动交接：继任者 ready 后请求立即交出 ──
# 不在这里直接 cutover（cutover 属于收尾步骤），而是写 restart-request 让
# Keep alive 退出 → 走正常收尾链路 → cutover.sh 等 serving。
# 继任者 ready 意味着基座已恢复、rsync 即将/已经开始，此时交出最省时。
if [ "$FORCE" = 1 ] && [ -f "$SID_FILE" ]; then
  _sid="$(cat "$SID_FILE" 2>/dev/null | tr -dc '0-9')"
  _st="$(handoff_new_state "$_sid")"
  case "$_st" in
    ready|rsync_started|rsync_done|serving)
      echo "🖐 [handoff-tick] 继任者已 ${_st} → 请求立即交出（写 restart-request）"
      # 与 Keep alive 的 REQUEST_FILE 同一路径；可用 HANDOFF_RESTART_REQUEST 覆盖
      # （测试/多实例隔离 —— 固定写 /tmp 会让测试误触真实轮次的提前收尾）。
      echo "手动交接：继任者 run=${_sid} state=${_st}" \
        > "${HANDOFF_RESTART_REQUEST:-/tmp/openclaw-restart-request}"
      rm -f "$FORCE_FILE"
      # 派发时已发过「准备中（手动）」，此处不再重复发同一条；
      # 真正交出由 cutover.sh 的「已交出」通知承接。
      ;;
    aborted)
      echo "⚠️ [handoff-tick] 手动交接失败：继任者已放弃（state=aborted），解除手动请求 → 保持正常保活"
      rm -f "$FORCE_FILE"
      ;;
    *)
      echo "[handoff-tick] 🖐 手动交接进行中：继任者 state=${_st:-<无标记>}，等 ready…"
      ;;
  esac
fi
exit 0
