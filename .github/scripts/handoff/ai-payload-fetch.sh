#!/usr/bin/env bash
# ── AI 交接快路径接收器 ──
# 旧轮把当前生效后端的冻结快照放进 rsync [ai] 模块；本脚本收货后：
#   · OmniRoute：直接装载命名卷；
#   · CliRelay/CLIProxyAPI：播种统一 prefetch 协议，由网关恢复函数消费；
# 任一路失败都写明确状态，网关继续使用 Dropbox 归档兜底。
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=protocol.sh
source "$here/protocol.sh"

OLD_TS_IP="${1:-}"
BACKEND_HINT="${2:-}"
[ -n "$OLD_TS_IP" ] || { echo "⚠️ [ai-fetch] 缺旧轮 IP，放弃直取"; exit 0; }
AI_PAYLOAD_DIR=/tmp/handoff-ai-payload
PF_DIR=/tmp/openclaw-prefetch
mkdir -p "$AI_PAYLOAD_DIR" "$PF_DIR"
exec >>/tmp/handoff-ai-fetch.log 2>&1
echo "[$(date '+%F %T')] ai-fetch pid=$$ src=${OLD_TS_IP}:${HANDOFF_RSYNC_PORT} hint=${BACKEND_HINT:-none}"

_cut="$(handoff_get "$HANDOFF_OLD_REMOTE" '.cutoff_epoch' 2>/dev/null || true)"
case "${_cut:-}" in ''|*[!0-9]*) _cut=0 ;; esac
if [ "$_cut" -gt 0 ]; then
  _TAKEOVER_TS=$(( _cut - 120 ))
else
  _TAKEOVER_TS=$(( $(date +%s) - 600 ))
fi

echo pending > /tmp/handoff-ai-fetch-state
printf '%s\n' "$$" > /tmp/handoff-ai-fetch.pid
rm -f "$AI_PAYLOAD_DIR"/{backend.name,backend.name.part,backend.package.rc,backend.package.rc.part,backend.rc,clirelay.tar.gz,clirelay.tar.gz.part,cliproxyapi.tar.gz,cliproxyapi.tar.gz.part,omnivol.tar,omnideploy.tar,dump.rc} \
  /tmp/handoff-ai-fast.ok /tmp/handoff-ai-fail.reason /tmp/handoff-ai-skip.reason \
  /tmp/handoff-ai-backend
rclone deletefile "${HANDOFF_REMOTE_DIR%/}/ai-fetch.json" >/dev/null 2>&1 || true
echo "[$(date '+%F %T')] baseline=${_TAKEOVER_TS}"

signal() {
  local state="$1" nf=/tmp/handoff-new-ai-fetch.json
  printf '{"ai_fetch":"%s","ts":%s}' "$state" "$(date +%s)" > "$nf" 2>/dev/null || true
  rclone copyto "$nf" "${HANDOFF_REMOTE_DIR%/}/ai-fetch.json" >/dev/null 2>&1 || true
  rm -f "$nf"
}

fail_fast() {
  local reason="$1"
  echo "$reason" > /tmp/handoff-ai-fail.reason
  echo failed > /tmp/handoff-ai-fetch-state
  echo "⚠️ [ai-fetch] $reason —— Dropbox 回退"
  signal giveup
  exit 0
}

skip_fast() {
  local reason="$1"
  echo "$reason" > /tmp/handoff-ai-skip.reason
  echo skipped > /tmp/handoff-ai-fetch-state
  echo "⏭️ [ai-fetch] $reason"
  signal skipped
  exit 0
}

# 网关若已启动，继续写入快照会覆盖正在使用的数据，必须停止接收。
check_gateway_ready() {
  local n
  for n in omniroute clirelay cli-proxy-api; do
    if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$n"; then
      skip_fast "${n} 已启动，停止直取"
    fi
  done
  [ -f /tmp/ai-gateway-started ] && skip_fast "AI 网关已启动，停止直取"
}

# 旧轮 handing_over 后 rsyncd 通常已经监听，但 Tailscale/daemon 交接存在一个
# 很短的可达性窗口。先做一次轻量模块探测：源在宽限期内仍不可达就立即让 gate
# 走 Dropbox，避免原来每 3 秒重复整次 rsync、直到 600s 才报 backend_payload_timeout。
# 2026-12-25：提前启动后（takeover 3.5 段）旧轮可能仍在打包，ai-archives 发布
# backend.package.rc 前模块列表可能为空或连接被拒 —— 探测只认“连接建立”（rc 0
# 或 rc 23/24 这类“已连上但列不到内容”），拒绝连接才计入宽限。
AI_RSYNC_PROBE_GRACE_SEC="${AI_RSYNC_PROBE_GRACE_SEC:-90}"
case "$AI_RSYNC_PROBE_GRACE_SEC" in ''|*[!0-9]*) AI_RSYNC_PROBE_GRACE_SEC=90 ;; esac
AI_RSYNC_PROBE_TIMEOUT_SEC="${AI_RSYNC_PROBE_TIMEOUT_SEC:-8}"
case "$AI_RSYNC_PROBE_TIMEOUT_SEC" in ''|*[!0-9]*) AI_RSYNC_PROBE_TIMEOUT_SEC=8 ;; esac

_probe_deadline=$(( $(date +%s) + AI_RSYNC_PROBE_GRACE_SEC ))
_probe_ok=0
_probe_attempt=0
while [ "$(date +%s)" -lt "$_probe_deadline" ]; do
  check_gateway_ready
  _probe_attempt=$(( _probe_attempt + 1 ))
  _probe_rc=0
  timeout "${AI_RSYNC_PROBE_TIMEOUT_SEC}s" rsync --list-only \
    --timeout="$AI_RSYNC_PROBE_TIMEOUT_SEC" \
    "rsync://${OLD_TS_IP}:${HANDOFF_RSYNC_PORT}/ai/" \
    >/tmp/handoff-ai-rsync-probe.log 2>&1 || _probe_rc=$?
  case "$_probe_rc" in
    0|23|24)
      _probe_ok=1
      echo "[$(date '+%F %T')] rsync 源探测成功（第 ${_probe_attempt} 次，rc=${_probe_rc}）" >>/tmp/handoff-ai-fetch.log
      break
      ;;
  esac
  echo "[$(date '+%F %T')] rsync 源暂不可达（第 ${_probe_attempt} 次，rc=${_probe_rc}），继续宽限" \
    >>/tmp/handoff-ai-fetch.log
  sleep 3
done
[ "$_probe_ok" = "1" ] || fail_fast rsync_source_unreachable

fresh() {
  local f="$1" m
  [ -f "$f" ] || return 1
  m="$(stat -c %Y "$f" 2>/dev/null || echo 0)"
  [ "${m:-0}" -ge "${_TAKEOVER_TS:-0}" ]
}

stage_prefetch() {
  local backend="$1" src="$2" name key
  case "$backend" in
    clirelay) name=CliRelay; key=clirelay ;;
    cliproxyapi) name=CLIProxyAPI; key=cliproxyapi ;;
    *) return 1 ;;
  esac
  [ -s "$src" ] || return 1
  tar -tzf "$src" >/dev/null 2>&1 || return 1
  rm -f "$PF_DIR/${name}.tar.gz" "$PF_DIR/${name}.tar.gz.part" \
    "$PF_DIR/${key}-tar.rc" "$PF_DIR/${key}-tar.pid"
  cp -f "$src" "$PF_DIR/${name}.tar.gz.part" || return 1
  mv -f "$PF_DIR/${name}.tar.gz.part" "$PF_DIR/${name}.tar.gz" || return 1
  printf '%s\n' "$$" > "$PF_DIR/${key}-tar.pid"
  printf '0\n' > "$PF_DIR/${key}-tar.rc"
  printf '%s\n' "$backend" > /tmp/handoff-ai-backend
  : > /tmp/handoff-ai-fast.ok
  echo ready > /tmp/handoff-ai-fetch-state
  echo "⚡ [ai-fetch] ${backend} 归档已由 rsync 直传并播种 prefetch"
  signal 'done'
  exit 0
}

# OmniRoute 需要持卷锁，防止网关在空卷上先启动；其他后端只播种包。
OMNI_VOL="${OMNIROUTE_VOLUME:-omniroute_omniroute-data}"
OMNI_IMG="${OMNIROUTE_IMAGE:-diegosouzapw/omniroute:latest}"
DEB_DIR="$HOME/omniroute"
_vol_lock=/tmp/omniroute-volume.lock
_deadline=$(( $(date +%s) + 600 ))
_vol_fd_open=0

while [ "$(date +%s)" -lt "$_deadline" ]; do
  check_gateway_ready
  rsync -a --partial --timeout=60 \
    "rsync://${OLD_TS_IP}:${HANDOFF_RSYNC_PORT}/ai/" "$AI_PAYLOAD_DIR/" \
    >/tmp/handoff-ai-fetch-rsync.log 2>&1 || true

  backend=""
  if fresh "$AI_PAYLOAD_DIR/backend.name"; then
    backend="$(tr -d '[:space:]' < "$AI_PAYLOAD_DIR/backend.name" 2>/dev/null || true)"
  elif fresh "$AI_PAYLOAD_DIR/dump.rc"; then
    # 兼容旧轮：只有 OmniRoute 的 0/1 标记才足以推断后端；
    # 新后端用 2 跳过该分支，继续等 backend.name 或消费继任参数。
    _dump_rc="$(tr -d '[:space:]' < "$AI_PAYLOAD_DIR/dump.rc" 2>/dev/null || true)"
    case "$_dump_rc" in
      0|1) backend=omniroute ;;
    esac
  fi
  [ -z "$backend" ] && [ -n "$BACKEND_HINT" ] && backend="$BACKEND_HINT"
  case "$backend" in
    omniroute|clirelay|cliproxyapi) ;;
    *) sleep 3; continue ;;
  esac
  printf '%s\n' "$backend" > /tmp/handoff-ai-backend

  if [ "$backend" = omniroute ]; then
    fresh "$AI_PAYLOAD_DIR/dump.rc" || { sleep 3; continue; }
    rc="$(tr -d '[:space:]' < "$AI_PAYLOAD_DIR/dump.rc" 2>/dev/null || true)"
    [ "$rc" = 0 ] || fail_fast "old_dump_rc=${rc:-empty}"
    fresh "$AI_PAYLOAD_DIR/backend.rc" || { sleep 3; continue; }
    rc="$(tr -d '[:space:]' < "$AI_PAYLOAD_DIR/backend.rc" 2>/dev/null || true)"
    [ "$rc" = 0 ] || fail_fast omniroute_payload_not_ready
    [ -s "$AI_PAYLOAD_DIR/omnivol.tar" ] && [ -s "$AI_PAYLOAD_DIR/omnideploy.tar" ] || { sleep 3; continue; }
    if ! tar tf "$AI_PAYLOAD_DIR/omnivol.tar" >/dev/null 2>&1 \
      || ! tar tf "$AI_PAYLOAD_DIR/omnideploy.tar" >/dev/null 2>&1; then
      _bad=$(( ${_bad:-0} + 1 ))
      [ "$_bad" -ge 3 ] && fail_fast old_payload_corrupt
      sleep 5
      continue
    fi
    if [ "$_vol_fd_open" = 0 ]; then
      exec 9>"$_vol_lock"
      if ! flock -x -w 180 9; then fail_fast volume_lock_timeout; fi
      _vol_fd_open=1
    fi
    check_gateway_ready
    mkdir -p "$DEB_DIR"
    tar xf "$AI_PAYLOAD_DIR/omnideploy.tar" -C "$DEB_DIR" 2>/dev/null || fail_fast old_deploy_extract_failed
    docker volume create "$OMNI_VOL" >/dev/null 2>&1 || true
    if docker run --rm --user root -v "${OMNI_VOL}:/target" -v "$AI_PAYLOAD_DIR:/src:ro" "$OMNI_IMG" \
         sh -c 'nice -n 19 ionice -c3 tar xf /src/omnivol.tar -C /target' >/dev/null 2>&1 \
      && docker run --rm --user root -v "${OMNI_VOL}:/data:ro" "$OMNI_IMG" \
         sh -c 'test -s /data/storage.sqlite -o -s /data/server.env' >/dev/null 2>&1; then
      : > /tmp/handoff-ai-fast.ok
      echo ready > /tmp/handoff-ai-fetch-state
      echo "⚡ [ai-fetch] OmniRoute 卷已由 rsync 直装 —— 跳过 Dropbox"
      signal 'done'
      exit 0
    fi
    fail_fast old_omnivol_install_failed
  else
    # backend.package.rc=0 只代表包已原子落到发送端；backend.rc 还要等
    # rsstt/z2a 等同轮归档完成后才发布，避免 AI 先起而上游仍用旧快照。
    fresh "$AI_PAYLOAD_DIR/backend.package.rc" || { sleep 3; continue; }
    package_rc="$(tr -d '[:space:]' < "$AI_PAYLOAD_DIR/backend.package.rc" 2>/dev/null || true)"
    [ "$package_rc" = 1 ] && fail_fast "${backend}_payload_unavailable"
    [ "$package_rc" = 0 ] || { sleep 3; continue; }
    fresh "$AI_PAYLOAD_DIR/backend.rc" || { sleep 3; continue; }
    rc="$(tr -d '[:space:]' < "$AI_PAYLOAD_DIR/backend.rc" 2>/dev/null || true)"
    [ "$rc" = 0 ] || fail_fast "${backend}_payload_not_ready"
    case "$backend" in
      clirelay) package="$AI_PAYLOAD_DIR/clirelay.tar.gz" ;;
      cliproxyapi) package="$AI_PAYLOAD_DIR/cliproxyapi.tar.gz" ;;
    esac
    if ! stage_prefetch "$backend" "$package"; then
      _backend_bad=$(( ${_backend_bad:-0} + 1 ))
      [ "$_backend_bad" -ge 3 ] && fail_fast "${backend}_payload_invalid"
      echo "⏳ [ai-fetch] ${backend} 直传包尚未完整（第 ${_backend_bad} 次），继续接收"
      sleep 5
    fi
  fi
done

fail_fast backend_payload_timeout
