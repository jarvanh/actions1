#!/usr/bin/env bash
# ── 继任轮 AI Dropbox 归档预取 ──
#
# 直传失败（或明确跳过）时，提前把「当前粘性后端」的 Dropbox 包放进
# /tmp/openclaw-prefetch，run-ai-gateway.sh 的 fetch_via_prefetch 会原子收货；
# 未命中/失败仍走原同步下载，纯增益、不参与正确性。
#
# 调用时机：ai_archives_done gate 之后（gate.sh 已放行 = 快路径命中或旧轮
# 数据已冻结上传），因此此刻下载的 Dropbox 包不可能旧于本轮口径。
set -uo pipefail

P="${HANDOFF_PREFETCH_DIR:-/tmp/openclaw-prefetch}"
SCRIPT="$P/pull-one-tar.sh"
LOG="$P/ai-archive-prefetch.log"
RCLONE_TIMEOUT_SEC="${HANDOFF_RCLONE_TIMEOUT_SEC:-30}"
case "$RCLONE_TIMEOUT_SEC" in ''|*[!0-9]*) RCLONE_TIMEOUT_SEC=30 ;; esac

rclone_bounded() {
  timeout "${RCLONE_TIMEOUT_SEC}s" rclone "$@"
}

log() {
  local line="[$(date '+%F %T')] $*"
  echo "$line"
  echo "$line" >> "$LOG" 2>/dev/null || true
}

valid_backend() {
  case "${1:-}" in
    omniroute|clirelay|cliproxyapi) return 0 ;;
    *) return 1 ;;
  esac
}

if [ -f /tmp/openclaw-handoff/aborted ]; then
  log "交接已放弃，跳过 AI Dropbox 预取"
  exit 0
fi

# 与 run-ai-gateway.sh 的起始后端选择同口径：显式 ai_backend →
# preferred → Dropbox 持久粘性状态 → 本轮镜像 → omniroute 默认。
BACKEND="${AI_BACKEND_INPUT:-auto}"
if [ "$BACKEND" = "auto" ] || ! valid_backend "$BACKEND"; then
  BACKEND="${AI_BACKEND_PREFERRED:-}"
fi
if ! valid_backend "$BACKEND" && [ -f /dropbox/self-hosted/ai-gateway/active-backend.env ]; then
  BACKEND="$(grep -m1 '^ACTIVE_BACKEND=' /dropbox/self-hosted/ai-gateway/active-backend.env 2>/dev/null | cut -d= -f2- || true)"
fi
if ! valid_backend "$BACKEND" && [ -f /tmp/active-ai-backend.env ]; then
  BACKEND="$(grep -m1 '^ACTIVE_BACKEND=' /tmp/active-ai-backend.env 2>/dev/null | cut -d= -f2- || true)"
fi
valid_backend "$BACKEND" || BACKEND=omniroute

case "$BACKEND" in
  omniroute)   NAME=OmniRoute;   KEY=omniroute;   LOWER=omniroute ;;
  clirelay)    NAME=CliRelay;    KEY=clirelay;    LOWER=clirelay ;;
  cliproxyapi) NAME=CLIProxyAPI; KEY=cliproxyapi; LOWER=cliproxyapi ;;
esac

# OmniRoute 裸卷已经直装命名卷时，不再重复下载同一份整包。
if [ "$BACKEND" = omniroute ] && [ -f /tmp/handoff-ai-fast.ok ]; then
  log "OmniRoute 裸卷快路径已命中，跳过整包预取"
  exit 0
fi

# 已有直传包、下载中或已有终态 rc → 交给原消费方，不重复启动。
if [ -s "$P/${NAME}.tar.gz" ] || [ -f "$P/${KEY}-tar.pid" ] || [ -f "$P/${KEY}-tar.rc" ]; then
  log "$NAME 预取任务已有状态，跳过重复启动"
  exit 0
fi

if [ ! -x "$SCRIPT" ]; then
  log "pull-one-tar.sh 不存在，保留原同步 Dropbox 路径"
  exit 0
fi

# 与 run-ai-gateway.sh / pull-one-tar.sh 同一套来源选择：
# 权威 = ai-gateway/<lower>.tar.gz；legacy 根包仅兜底。
CANON="dropbox:self-hosted/ai-gateway/${LOWER}.tar.gz"
LEGACY="dropbox:self-hosted/${NAME}.tar.gz"
REMOTE="$CANON"
if ! rclone_bounded lsf "$REMOTE" >/dev/null 2>&1; then
  REMOTE="$LEGACY"
fi
if ! rclone_bounded lsf "$REMOTE" >/dev/null 2>&1; then
  log "$NAME 归档不存在（${CANON} / ${LEGACY}），跳过预取"
  exit 0
fi

BYTES="$(rclone_bounded size --json "$REMOTE" 2>/dev/null | jq -r '.bytes // 0' 2>/dev/null || echo 0)"
case "$BYTES" in ''|*[!0-9]*) BYTES=0 ;; esac
if [ "$BYTES" -le 0 ]; then
  log "$NAME 归档体积探测失败，跳过预取"
  exit 0
fi

# 下载包后还要解包；沿用 cold-artifacts 的 2× 包体积 + 512MB 空间门槛。
AVAIL_KB="$(df -Pk /tmp 2>/dev/null | awk 'NR==2 {print $4}')"
case "$AVAIL_KB" in ''|*[!0-9]*) AVAIL_KB=0 ;; esac
NEED_KB=$(( BYTES / 1024 * 2 + 512 * 1024 ))
if [ "$AVAIL_KB" -lt "$NEED_KB" ]; then
  log "$NAME 预取跳过：/tmp 空间不足（available=${AVAIL_KB}KB required=${NEED_KB}KB）"
  exit 0
fi

nohup bash "$SCRIPT" "$NAME" "$P" >"$P/${KEY}-tar.out" 2>&1 &
PID=$!
printf '%s\n' "$PID" > "$P/${KEY}-tar.pid"
log "已后台预取 $NAME.tar.gz（remote=$REMOTE bytes=$BYTES pid=$PID）"
