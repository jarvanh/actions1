#!/usr/bin/env bash
# ── 交出瞬间的「AI 栈快照」（Phase 1.5，2026-11-10）──
#
# 要解决的问题：「整体下线」的长杆不是聊天网关，而是模型通道 ——
# 继任者的上游/AI 步骤原来要等旧轮**整段最终归档**跑完（archives_done，
# 生产实测 ~250-300s）才能从 Dropbox 取到新鲜数据起服务。于是聊天路径几十秒
# 恢复，整体却要 8 分钟。
#
# 本脚本在 cutover 里**后台**执行（与继任者的 rsync 并行）：
#   1. 停 AI 栈（workbuddy / zcode2api / qingyan / autoclaw / omniroute / rsstt）
#      —— 与生产收尾同一套 services.sh stop，幂等，之后 stage A 再停是 no-op
#   2. 只归档 AI 自己的数据（当前生效后端 + rsstt + zcode2api-data + autoclaw stats）
#      —— 服务已停，是静树，比原来的活库在线备份更一致
#   3. 上传完成写**独立** marker（ai.json，不碰 old.json：旧轮的交接状态机
#      还会写 handoff_done/archives_done，两个写入方共用一份文件会互相覆盖，
#      继任者 takeover 末尾的 handing_over 复核也会被误判）
#
# 失败语义：任何一步失败都不写 ai.json。继任者的 gate 会超时放行（降级用基座
# 数据续命，此时无人写入、不丢数据，只是旧）；旧轮的 stage A 照常归档（若
# omniroute 因已停止导致在线备份失败，本脚本会把它重新拉起，保证 stage A 可用）。
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=protocol.sh
source "$here/protocol.sh"
handoff_init

GW="${GITHUB_WORKSPACE:-/home/runner/actions-repo}"
LOG=/tmp/handoff-ai-archives.log
# 2026-11-10 事故加固：本脚本会**停止真实服务**，故要求「本机确已进入收尾」——
# 状态目录存在 successor-run-id（只由已武装交接的旧轮写入），否则直接拒跑。
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=protocol.sh
source "$here/protocol.sh"
handoff_init
_owner="$(handoff_get "$HANDOFF_OLD_REMOTE" '.old_run')"
_sid_file="$HANDOFF_STATE_DIR/successor-run-id"
# 2026-11-11：owner 只告警不拒跑 —— cutover（0b4c1fd）已保证先写 handing_over 再拉起
# 本脚本，正常时 owner=本 run；若仍是上一轮 owner 说明 marker 写入失败，此时本机确已
# 进入收尾，停 AI 栈仍正确，只是 marker 不可信 → 继任者闸门走超时降级（不再白停 25min）
if [ "$_owner" != "${GITHUB_RUN_ID:-}" ]; then
  echo "⚠️ [ai-archives] old.json owner=${_owner:-<无>} ≠ 本 run ${GITHUB_RUN_ID:-<无>}（marker 写入可能失败），继续执行"
fi
_pfx="dropbox:self-hosted"
exec >"$LOG" 2>&1
echo "[$(date '+%F %T')] ai-archives start (run=${GITHUB_RUN_ID:-?})"

fail_flag=0
stop_svc() { bash "$GW/.github/scripts/services/services.sh" stop "$1" 2>/dev/null || true; }

# ── 1. autoclaw 累计用量回推（必须在停进程之前：运行中该文件被周期改写，
#      停止前的最后一次读取即终值；与生产收尾 3b-1 同口径）──
STATS_LOCAL=/dropbox/self-hosted/autoclaw-proxy/app/lifetime_stats.json
STATS_REMOTE="${AUTOCLAW_STATS_REMOTE:-${_pfx}/autoclaw-proxy/lifetime_stats.json}"
if [ -f "$STATS_LOCAL" ]; then
  rclone copyto "$STATS_LOCAL" "$STATS_REMOTE" >/dev/null 2>&1 \
    && echo "✅ autoclaw lifetime_stats 回推" || echo "⚠️ autoclaw stats 回推失败"
fi

# ── 2. 停 AI 栈（顺序：宿主进程 → 容器；与生产收尾批 2 同源）──
for s in workbuddy zcode2api qingyan autoclaw; do stop_svc "$s"; done
docker stop omniroute >/dev/null 2>&1 || true
# CliRelay/CLIProxyAPI 的应用容器要先停，保留 postgres 容器给
# create-clirelay-archive.sh 执行一致的 pg_dump；否则交出后仍可能有新写入。
docker stop cli-proxy-api clirelay clirelay-updater clirelay-clirelay-updater-1 >/dev/null 2>&1 || true
# oh-my-cpa 是 CPA 后端的管理/用量面板：需先停才能静止其 SQLite 卷，
# 否则顺带包会在运行中拷贝（主库 + WAL 不一致）。updater 同停避免自愈重拉。
docker stop oh-my-cpa oh-my-cpa-updater >/dev/null 2>&1 || true
docker stop rss-to-telegram >/dev/null 2>&1 || true
echo "✅ AI 栈已停（workbuddy/zcode2api/qingyan/autoclaw/omniroute/rsstt）"

# ── 2.5 Phase 2b 快路径：裸 dump OmniRoute 命名卷（**不做** VACUUM INTO / 压缩）
# 为什么这么做：原归档脚本在容器内对 ~2GB 库做 VACUUM INTO + pigz，实测 4-8min，
# 这段时间直接决定模型通道何时可用（交出后旧轮 AI 栈已停，谁都在等它）。
# 裸 tar 卷只要 10-20s；继任者 rsync 直取 540MB 仅需数秒（实测 tailnet 88-150MB/s）。
# 一致性：容器已停 → 卷是静树，裸 dump 与 VACUUM 快照等价（零丢失不变）。
PAYLOAD=/tmp/handoff-ai-payload
mkdir -p "$PAYLOAD"
rm -f "$PAYLOAD/omnivol.tar" "$PAYLOAD/omnideploy.tar" "$PAYLOAD/dump.rc" \
  "$PAYLOAD/backend.name" "$PAYLOAD/backend.package.rc" "$PAYLOAD/backend.rc" \
  "$PAYLOAD/clirelay.tar.gz" "$PAYLOAD/clirelay.tar.gz.part" \
  "$PAYLOAD/cliproxyapi.tar.gz" "$PAYLOAD/cliproxyapi.tar.gz.part"
# 先确定交出瞬间真正生效的后端。继任者应优先接收这个后端的快照；
# 当前生效的是 CliRelay/CLIProxyAPI 时，不再无条件制作无用的 OmniRoute 裸卷。
ACTIVE_BACKEND="omniroute"
if [ -f /tmp/active-ai-backend.env ]; then
  ACTIVE_BACKEND="$(grep '^ACTIVE_BACKEND=' /tmp/active-ai-backend.env 2>/dev/null | tail -n 1 | cut -d= -f2- || true)"
fi
case "$ACTIVE_BACKEND" in
  omniroute|clirelay|cliproxyapi) ;;
  *) ACTIVE_BACKEND=omniroute ;;
esac
printf '%s\n' "$ACTIVE_BACKEND" > "$PAYLOAD/backend.name.part"
mv -f "$PAYLOAD/backend.name.part" "$PAYLOAD/backend.name"
echo "🎯 [ai-archives] 交接快路径后端=${ACTIVE_BACKEND}"
_omni_vol="${OMNIROUTE_VOLUME:-omniroute_omniroute-data}"
_omni_img="${OMNIROUTE_IMAGE:-diegosouzapw/omniroute:latest}"
# 排除 storage-backup.sqlite：那是归档脚本 VACUUM INTO 的中间产物（~2GB），
# 活库 storage.sqlite 才是真数据（容器已停 → 它是静树且已 checkpoint）。
# 不排除的话每轮要多搬 2GB（实测卷 4.19GB，其中 1.98GB 是它）。
if [ "$ACTIVE_BACKEND" != "omniroute" ]; then
  # 这里不是失败：后端快路径会使用下方对应的 CliRelay/CLIProxyAPI 包。
  echo 2 > "$PAYLOAD/dump.rc"
  echo "⏭️ [ai-archives] 当前后端=${ACTIVE_BACKEND}，跳过 OmniRoute 裸卷 dump"
elif docker run --rm --user root -v "${_omni_vol}:/data:ro" "$_omni_img" \
     sh -c 'nice -n 19 ionice -c3 tar cf - -C /data --exclude=./storage-backup.sqlite .' > "$PAYLOAD/omnivol.tar" 2>/tmp/omnivol-dump.err \
   && [ -s "$PAYLOAD/omnivol.tar" ]; then
  echo "⚡ [ai-archives] OmniRoute 卷裸 dump 完成（$(du -h "$PAYLOAD/omnivol.tar" | awk '{print $1}')，$(date '+%T')）"
else
  rm -f "$PAYLOAD/omnivol.tar"
  echo "⚠️ [ai-archives] 卷裸 dump 失败：$(tail -n 2 /tmp/omnivol-dump.err 2>/dev/null | tr '\n' ' ')"
  echo 1 > "$PAYLOAD/dump.rc"
fi
if [ "$ACTIVE_BACKEND" != "omniroute" ]; then
  echo 2 > "$PAYLOAD/dump.rc"
elif [ -d "$HOME/omniroute" ] && tar cf "$PAYLOAD/omnideploy.tar" -C "$HOME/omniroute" . 2>/dev/null; then
  echo "⚡ [ai-archives] OmniRoute 部署目录已投递（compose+.env）"
else
  rm -f "$PAYLOAD/omnideploy.tar"
  echo "⚠️ [ai-archives] 部署目录 dump 失败"
fi

# ── 3. 归档并上传（复用归档循环步骤已写好的脚本；服务已停 → 静树）──
# 2026-11-11：rsstt 用的是 `sudo tar`（数据目录 root 属主），产物也是 root 属主，
# 而 /tmp 带 sticky 位 → 普通 rm 报 "Operation not permitted"。生产收尾路径早有
# `|| sudo rm` 兜底，这里补齐（否则每轮交接都刷一条假错误）。
rm_out() { rm -f "$1" 2>/dev/null || sudo -n rm -f "$1" 2>/dev/null || true; }

archive_upload() { # <脚本> <本地包> <远端对象> <标签> [payload名] [状态文件] [critical=1]
  local script="$1" out="$2" remote="$3" label="$4" payload="${5:-}" status="${6:-}" critical="${7:-1}"
  local payload_ok=0
  local remote_ok=0
  archive_last_remote_ok=0
  rm_out "$out"
  if [ ! -f "$script" ]; then
    echo "⚠️ ${label}: 归档脚本缺失 $script"
    [ "$critical" = 1 ] && fail_flag=1
    archive_last_remote_ok=0
    [ -n "$status" ] && printf '1\n' > "$PAYLOAD/${status}.part" && mv -f "$PAYLOAD/${status}.part" "$PAYLOAD/$status"
    return 1
  fi
  # 打包输出必须留证（原 >/dev/null 导致交接失败时查不到是 SQLite 锁、
  # rsync 还是超时，2026-12-13 run 49050841960 实锤）：追加到 $LOG 并回显尾部。
  local _pkg_attempt=1 _pkg_rc=0
  while true; do
    {
      echo "--- [archive_upload $label] 打包第 ${_pkg_attempt} 次: bash $script $out"
      timeout 300 bash "$script" "$out"
    } >>"$LOG" 2>&1 || _pkg_rc=$?
    [ "$_pkg_rc" = 0 ] && [ -s "$out" ] && break
    [ "$_pkg_attempt" -ge 3 ] && break
    echo "⚠️ ${label}: 打包第 ${_pkg_attempt} 次失败（rc=${_pkg_rc}），2s 后重试；详见 $LOG" 
    _pkg_attempt=$(( _pkg_attempt + 1 ))
    _pkg_rc=0
    sleep 2
  done
  if [ "$_pkg_rc" != 0 ] || [ ! -s "$out" ]; then
    echo "⚠️ ${label}: 打包失败"
    # 旁路数据（critical=0）失败不参与 ai.json marker 判定，避免拖住继任者闸门。
    [ "$critical" = 1 ] && fail_flag=1
    archive_last_remote_ok=0
    rm_out "$out"
    [ -n "$status" ] && printf '1\n' > "$PAYLOAD/${status}.part" && mv -f "$PAYLOAD/${status}.part" "$PAYLOAD/$status"
    return 1
  fi
  # Phase 2：先投到 rsync payload 目录（继任者可直取），再传 Dropbox（保底）。
  # 顺序刻意如此：rsync 直取更快，越早可见越好；Dropbox 是失败回退路径。
  if [ -n "$payload" ]; then
    mkdir -p /tmp/handoff-ai-payload
    rm -f "/tmp/handoff-ai-payload/${payload}" "/tmp/handoff-ai-payload/${payload}.part"
    if cp -f "$out" "/tmp/handoff-ai-payload/${payload}.part" 2>/dev/null \
      && tar -tzf "/tmp/handoff-ai-payload/${payload}.part" >/dev/null 2>&1 \
      && mv -f "/tmp/handoff-ai-payload/${payload}.part" "/tmp/handoff-ai-payload/${payload}"; then
      echo "✅ ${label} 已投递 rsync payload（${payload}，$(du -h "$out" | awk '{print $1}')）"
      payload_ok=1
    else
      rm -f "/tmp/handoff-ai-payload/${payload}" "/tmp/handoff-ai-payload/${payload}.part"
      echo "⚠️ ${label}: payload 投递失败（继任者将走 Dropbox 回退）"
    fi
  fi
  if [ -n "$status" ]; then
    # 状态文件采用 rc 语义：0=直传包已就绪，1=直传包不可用。
    # payload_ok 是布尔成功标记（1=成功），写入协议文件时必须转换为 rc。
    local payload_rc=1
    [ "$payload_ok" = "1" ] && payload_rc=0
    printf '%s\n' "$payload_rc" > "$PAYLOAD/${status}.part"
    mv -f "$PAYLOAD/${status}.part" "$PAYLOAD/$status"
  fi
  if rclone copyto "$out" "$remote" --dropbox-chunk-size 128M >/dev/null 2>&1; then
    echo "✅ ${label} 上传完成 ($(du -h "$out" | awk '{print $1}'))"
    remote_ok=1
  else
    echo "⚠️ ${label}: 上传失败"; [ "$critical" = 1 ] && fail_flag=1
  fi
  archive_last_remote_ok="$remote_ok"
  rm_out "$out"
  [ "$remote_ok" = "1" ]
}

# 当前生效后端先投递直传包；状态文件原子落地后，继任者即可开始下载。
case "${ACTIVE_BACKEND:-omniroute}" in
  clirelay)
    archive_upload /tmp/create-clirelay-archive.sh /tmp/CliRelay-early.tar.gz \
      ${_pfx}/ai-gateway/clirelay.tar.gz CliRelay clirelay.tar.gz backend.package.rc
    ;;
  cliproxyapi)
    archive_upload /tmp/create-cliproxyapi-archive.sh /tmp/CLIProxyAPI-early.tar.gz \
      ${_pfx}/ai-gateway/cliproxyapi.tar.gz CLIProxyAPI cliproxyapi.tar.gz backend.package.rc
    # oh-my-cpa 数据独立投递（2026-12-14 照 rsstt）：独立脚本独立成包，
    # rc=3（无卷/空库）跳过、rc=4 失败保留云端好包、不拖主包状态。
    # 2026-12-14 明细拆分：独立写 omc-data.rc / .size 状态文件，供收尾阶段
    # 在「已在交接瞬间归档」提前返回时单独记一条 omc-data.tar.gz，
    # 不再被折叠进 aigateway 的 skip 行（主人确认两者应是两条分开记录）。
    _omc_rc=1; _omc_size=0
    if [ -f /tmp/create-omc-archive.sh ] && bash /tmp/create-omc-archive.sh /tmp/omc-early.tar.gz >/dev/null 2>&1; then
      if rclone copyto /tmp/omc-early.tar.gz ${_pfx}/ai-gateway/omc-data.tar.gz --dropbox-chunk-size 128M >/dev/null 2>&1; then
        _omc_rc=0
        _omc_size=$(stat -c%s /tmp/omc-early.tar.gz 2>/dev/null || echo 0)
        echo "✅ oh-my-cpa 数据卷已投递 Dropbox（omc-data.tar.gz）"
      else
        _omc_rc=1
        echo "⚠️ oh-my-cpa 数据卷上传失败（CPA 主包已就绪，继任者 OMC 将空卷起）"
      fi
      rm -f /tmp/omc-early.tar.gz
    else
      _omc_rc=3
      echo "⏭️ oh-my-cpa 数据卷交接归档跳过（无卷/空库/脚本缺失）"
    fi
    # 状态文件原子落地：rc 语义 0=成功 1=失败 2=跳过；size 为成功包字节数。
    printf '%s\n' "$_omc_rc" > "$PAYLOAD/omc-data.rc.part"
    mv -f "$PAYLOAD/omc-data.rc.part" "$PAYLOAD/omc-data.rc"
    printf '%s\n' "$_omc_size" > "$PAYLOAD/omc-data.size.part"
    mv -f "$PAYLOAD/omc-data.size.part" "$PAYLOAD/omc-data.size"
    ;;
esac

# archive_last_remote_ok 是上传层的布尔值（1=Dropbox 上传成功），而 *.rc
# 使用进程退出码语义（0=成功、1=失败），这里必须显式转换，不能直接写入。
archive_upload /tmp/create-rsstt-archive.sh          /tmp/rsstt-early.tar.gz      ${_pfx}/rsstt.tar.gz         rsstt "" "" 0 || true
_rsstt_rc=1
[ "${archive_last_remote_ok:-0}" = "1" ] && _rsstt_rc=0
printf '%s\n' "$_rsstt_rc" > "$PAYLOAD/rsstt.rc.part"
mv -f "$PAYLOAD/rsstt.rc.part" "$PAYLOAD/rsstt.rc"
archive_upload /tmp/create-zcode2api-data-archive.sh /tmp/z2a-early.tar.gz        ${_pfx}/zcode2api-data.tar.gz zcode2api-data "" "" 0 || true
_z2a_rc=1
[ "${archive_last_remote_ok:-0}" = "1" ] && _z2a_rc=0
printf '%s\n' "$_z2a_rc" > "$PAYLOAD/z2a.rc.part"
mv -f "$PAYLOAD/z2a.rc.part" "$PAYLOAD/z2a.rc"

# 到这里 AI 数据面已齐（OmniRoute 裸 dump + rsstt + z2a 均已就绪）→ 才对外发就绪信号。
# 顺序是正确性要求：dump.rc 一旦出现，继任者会立即装载并起上游，
# 若 rsstt/z2a 还没上传，它们就会拿到陈旧数据（零丢失破口）。
if [ "$ACTIVE_BACKEND" = "omniroute" ] && [ -s "$PAYLOAD/omnivol.tar" ] && [ -s "$PAYLOAD/omnideploy.tar" ]; then
  echo 0 > "$PAYLOAD/dump.rc"
  echo "✅ [ai-archives] 快路径就绪信号已发（dump.rc=0，$(date '+%T')）"
elif [ "$ACTIVE_BACKEND" = "omniroute" ]; then
  # 明确写失败标记，避免继任者把「部署目录缺失」误认为仍在传输而白等
  # 600s；Dropbox 归档仍由后续路径兜底。
  echo 1 > "$PAYLOAD/dump.rc"
  echo "⚠️ [ai-archives] 快路径未就绪（dump.rc=1，Dropbox 兜底）"
else
  # 非 OmniRoute 后端用 backend.package.rc/backend.rc 表达状态；dump.rc=2
  # 仅表示「跳过 OmniRoute 裸卷」，不是失败，避免日志制造假告警。
  echo "ℹ️ [ai-archives] 当前后端=${ACTIVE_BACKEND}，跳过 OmniRoute 裸卷 dump（dump.rc=2）"
fi

# ── 3b. 慢路径（Dropbox 整包，回退/冷启动用）：放在快路径信号之后，
#       不影响模型通道的恢复时间，旧轮 VM 有 ~20min 预算慢慢做完。
# AI 后端三选一（与生产收尾同口径：只刷当前生效后端的包）
#
# 2026-11-18 修（run 44205288565 实锤）：交接场景容器已停 →
# create-omniroute-archive.sh 走 volume-snapshot 分支，而它要 tar 的
# storage-backup.sqlite 是周期归档结束时删掉的中间产物（卷里没有）→
# 打包必失败 → 「OmniRoute: 打包失败」→ fail_flag=1 → 不写 ai.json marker
# → 继任者 gate 被迫超时放行（每轮白等）。
# 而本步慢路径产物本来就会被 stage A（容器重新拉起后约 10min）用规范
# VACUUM 打包覆盖上传；快路径 omnivol.tar 也已交付继任者 →
# 这里直接跳过 OmniRoute 打包（不计失败），并标记需重新拉起容器供 stage A。
case "${ACTIVE_BACKEND:-omniroute}" in
  omniroute)
    echo "⏭️ OmniRoute 慢路径打包跳过（容器已停 → VACUUM 打包器必失败；stage A 会重新归档覆盖）"
    _omni_restart=1
    ;;
esac

case "${ACTIVE_BACKEND:-omniroute}" in
  omniroute)
    _backend_rc="$(cat "$PAYLOAD/dump.rc" 2>/dev/null || echo 1)"
    ;;
  clirelay)
    _backend_rc="$(cat "$PAYLOAD/backend.package.rc" 2>/dev/null || echo 1)"
    ;;
  cliproxyapi)
    _backend_rc="$(cat "$PAYLOAD/backend.package.rc" 2>/dev/null || echo 1)"
    ;;
esac
# 2026-12-13 解耦：rsstt/z2a 是旁路数据，与 AI 网关起服务无关（它们另有
# Dropbox 归档 + 20min 周期归档兜底）。失败只告警不再拉低 backend.rc，
# 否则一个 1.4MB 的小包失败会让已直传成功的 13MB 后端包被整体废弃
# （run 49050841960 实锤：package.rc=0 但 backend.rc 被 z2a.rc=1 拉红）。
_sidetrack_rc=0
[ "$(cat "$PAYLOAD/rsstt.rc" 2>/dev/null || echo 1)" = "0" ] || _sidetrack_rc=1
[ "$(cat "$PAYLOAD/z2a.rc" 2>/dev/null || echo 1)" = "0" ] || _sidetrack_rc=1
[ "$_sidetrack_rc" = 0 ] || echo "⚠️ [ai-archives] 旁路数据未直传就绪（rsstt.rc=${_rsstt_rc:-1}，z2a.rc=${_z2a_rc:-1}），不阻塞 AI 快路径，走各自 Dropbox 兜底"
printf '%s\n' "${_backend_rc:-1}" > "$PAYLOAD/backend.rc.part"
mv -f "$PAYLOAD/backend.rc.part" "$PAYLOAD/backend.rc"
echo "ℹ️ [ai-archives] 当前生效后端=${ACTIVE_BACKEND}，直传 backend.rc=${_backend_rc:-1}（rsstt.rc=${_rsstt_rc:-1}，z2a.rc=${_z2a_rc:-1}）"


# ── 4. omniroute 归档失败的兜底：重新拉起容器，保证旧轮 stage A 的在线备份
#      （docker exec sqlite3）仍可用 —— 否则 stage A 每轮都会报归档失败 ──
if { [ "$fail_flag" != "0" ] || [ "${_omni_restart:-0}" = "1" ]; } && [ "${ACTIVE_BACKEND:-omniroute}" = "omniroute" ]; then
  echo "🔄 重新拉起 omniroute 以保证 stage A 在线备份可用"
  ( cd /home/runner/omniroute 2>/dev/null && docker compose up -d >/dev/null 2>&1 ) || true
fi

# ── 5. 成功则写 marker（独立文件，避免与 old.json 的交接状态机互踩）──
if [ "$fail_flag" = "0" ]; then
  printf '{"protocol":%d,"old_run":%s,"state":"done","ts":%s}' \
    "$HANDOFF_PROTOCOL" "${GITHUB_RUN_ID:-0}" "$(date +%s)" | rclone rcat "$HANDOFF_AI_REMOTE" >/dev/null 2>&1
  : > /tmp/handoff-ai-archives.ok
  echo "[$(date '+%F %T')] ai-archives done → ai.json=done"
else
  echo "[$(date '+%F %T')] ai-archives 有失败项，不写 marker（继任者 gate 将超时放行）"
fi
