#!/usr/bin/env bash
# serving 存活心跳（2026-12-29 加，配合 guard.sh 的终极兜底）。
# 作用：每个真正进入 serving 的 run（普通轮 / 交接继任者）持续把自己的存活
# 状态写到一个共享 Dropbox 对象；guard.sh 在 GitHub API 异常或「长时间无
# serving 轮」时读它，判断是否必须强制放行本轮，避免全链互相让位造成
# 服务彻底中断。
#
# 写入方：仅处于 serving 状态的 run（Keep alive 内部每 60s 调用一次）。
# 读取方：guard.sh（启动闸）。
# 格式：{"run_id":<id>,"state":"serving","ts":<epoch>,"host":"openclaw"}
set -uo pipefail

BEAT_FILE="dropbox:self-hosted/handoff/serving-heartbeat.json"
_run_id="${1:-${GITHUB_RUN_ID:-}}"
case "$_run_id" in ''|*[!0-9]*) exit 0 ;; esac
_ts="$(date +%s)"
_host="${HANDOFF_SERVING_HOST:-openclaw}"
printf '{"run_id":%s,"state":"serving","ts":%s,"host":"%s"}\n' \
  "$_run_id" "$_ts" "$_host" > /tmp/serving-heartbeat.json.tmp
timeout 30 rclone copyto /tmp/serving-heartbeat.json.tmp "$BEAT_FILE" >/dev/null 2>&1 || true
rm -f /tmp/serving-heartbeat.json.tmp
