#!/usr/bin/env bash
# 继任者接管（workflow「Handoff takeover」步骤本体；Phase 1，2026-11-10）。
# 在「Install Cloudflared」之后、「上游服务」各步之前执行 —— 上游各步带 gate，
# 会在本步放行后才真正起服务，保证它们读到旧轮的最终归档而非 20min 前的基座。
#
# 流程：ready 标记 → 等旧轮 handing_over（≤25min，盯旧轮 run 死活）→
#       rsync 增量直传（oc ∥ zc，绕开 Dropbox 单流）→ state 库 quick_check →
#       rsync_done 标记。之后 workflow 继续走原启动链（网关在 Run OpenClaw 起来）。
# 任一环失败 → 自我取消整个 run（gh run cancel 是 step 内终止 job 的唯一手段），
# 数据零丢失由旧轮的传统收尾兜底（归档照常上传，cron/下一轮从归档恢复）。
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=protocol.sh
source "$here/protocol.sh"
handoff_init

# serve 轮直通（YAML 的 if 已闸一层，这里兜底）
handoff_is_successor || { echo "ℹ️ [takeover] 非 handoff 轮，跳过"; exit 0; }

EXCLUDES="/tmp/handoff-oc-excludes.txt"
cat > "$EXCLUDES" <<'EOF_EXCL'
/logs/**
/cache/**
/backups/**
ai-gateway/clirelay/postgres-data/***
ai-gateway/clirelay/redis-data/***
ai-gateway/*/logs/***
browser/*/Crashpad/**
browser/*/GPUCache/**
browser/*/Code Cache/**
browser/*/GrShaderCache/**
browser/*/GraphiteDawnCache/**
SingletonLock
SingletonSocket
SingletonCookie
# 2026-12-31 根因修复：*.lock 只锚定进程锁目录，不再全局排（会排掉
# sync-work/zcode2api/uv.lock，git 跟踪文件）。与 openclaw.yml 归档侧同口径。
/state/*.lock
/tmp/**/*.lock
*.pid
*.jsonl.lock
health-watchdog.env
workspace/MinOrder/node_modules
workspace/MinOrder/**/node_modules
workspace/MinOrder/target
workspace/MinOrder/**/target
EOF_EXCL
# 与 create-openclaw-archive.sh 的 rsync 排除清单**必须逐条一致**（改任一侧先看这里）：
#   • 一致项：logs/cache/backups/浏览器缓存/锁文件/health-watchdog.env/MinOrder 构建产物
#   • 2026-11-20 修：logs/cache/backups 必须写成 /logs/**（前导斜杠锚定传输根）。
#     不锚定时 rsync 按「路径尾部」匹配，会把 MinOrder 里任何同名目录一起排掉 ——
#     实测 `cache/**` 吞掉了 yudao-common/.../util/cache/CacheUtils.java，
#     冷启动后工作树缺文件（.git 里还有，但构建先炸）。
#   • 口径：workspace/MinOrder 的**源码内容与 .git 必须传**（本地工作目录，旧机
#     销毁后是唯一副本，主人 2026-11-20 明确要求）；**node_modules/target 排除**，
#     与归档侧逐条一致（2026-11-20 起不再有「刻意差异」）。
#     2026-11-20 事故（run 44685554069）：MinOrder 里 root 属主的
#     node_modules/.bin/* 读不了 → rsync 发送端 Permission denied (13) → rc=23
#     → 继任者 abort → 退化冷启动（下线 8.5 分钟，正常 2-4 分钟）。
#     这两类都是可再生构建产物（npm install / cargo build），且体积占 MinOrder
#     绝大部分 —— 排除即可，源码一并传输不受影响。
# 2026-11-20 对齐（实测 run 44644410298）：backups/** 与 health-watchdog.env 是
# 2026-11-19 归档瘦身时加到归档侧的，takeover 侧漏改 → 继任者基座里本就没有这两个，
# 旧轮却把 backups（2.2G）当「增量」整目录重传，白吃 780s 超时的一大半余量。
# health-watchdog.env 由本机 watchdog 每轮重装重建，搬旧版还有覆盖凭据的前科
#（2026-11-11 / 11-19 两次事故）。

abort_takeover() { # <原因>
  echo "⛔ [takeover] 接管失败：$1 → 自我取消（数据由旧轮传统收尾兜底，零丢失）"
  handoff_put "$HANDOFF_NEW_REMOTE" "$(handoff_new_json aborted)"
  : > "$HANDOFF_STATE_DIR/aborted"
  handoff_gh run cancel "${GITHUB_RUN_ID}" --repo "${GITHUB_REPOSITORY}" >/dev/null 2>&1 || true
  sleep 30   # 给取消传播留时间；若仍在跑，后续 gate 会再垫 45s
  exit 1
}

_TAKEOVER_T0=$(date +%s)
echo "[takeover] 继任轮接管开始（old_run=${HANDOFF_OF}）"

# ── 1. 基座在场校验（Install OpenClaw / Restore ZCode 都在前序步骤完成）──
[ -s "$HOME/.openclaw/openclaw.json" ] || abort_takeover "主包基座未恢复（~/.openclaw/openclaw.json 缺失）"

# ── 2. ready 标记：旧轮的 T-4min 看门狗认的就是它 ──
handoff_put "$HANDOFF_NEW_REMOTE" "$(handoff_new_json ready)"
echo "✅ [takeover] ready 已写（等旧轮死线交出，≤${HANDOFF_CUTOVER_WAIT_SEC}s）"
bash "$here/handoff-notify.sh" ready "elapsed=$(( $(date +%s) - _TAKEOVER_T0 ))" \
  "new_run=${GITHUB_RUN_ID:-}" || true

# ── 3. 等 CUTOVER（盯标记 + 盯旧轮 run 死活）──
_ns=""
_ok=0
for _i in $(seq 1 $(( HANDOFF_CUTOVER_WAIT_SEC / 5 ))); do
  _ns="$(handoff_old_state "${HANDOFF_OF}")"
  case "$_ns" in
    handing_over) _ok=1; break ;;
    handoff_done|handoff_aborted) abort_takeover "旧轮标记已到 $_ns（交接已被回退）" ;;
  esac
  if [ $((_i % 6)) -eq 0 ]; then   # 每 30s 看一眼旧轮死活：死了就早放弃，把恢复让给 cron
    case "$(handoff_run_status "${HANDOFF_OF}")" in
      completed|failure|cancelled) abort_takeover "旧轮 run=${HANDOFF_OF} 已 $_ns 未交出（提前死/被取消）" ;;
    esac
  fi
  sleep 5
done
[ "$_ok" = "1" ] || abort_takeover "等 CUTOVER 超时（${HANDOFF_CUTOVER_WAIT_SEC}s，旧轮 state=${_ns:-<无标记>}）"
OLD_TS_IP="$(rclone cat "$HANDOFF_OLD_REMOTE" 2>/dev/null | jq -r '.old_ts_ip // empty' 2>/dev/null | head -n 1)"
case "${OLD_TS_IP:-}" in ''|*[!0-9.]*) abort_takeover "handing_over 缺 old_ts_ip" ;; esac
echo "🤝 [takeover] 旧轮已交出（rsync 源 ${OLD_TS_IP}:${HANDOFF_RSYNC_PORT}）"

# ── 3.5 AI 整包直取：拿到 handing_over 源地址后立即启动 ──
# 原先放在 oc/zc 增量同步之后。主包通常要数十秒到数分钟，期间旧轮可能已经
# 收到 serving 并关闭 rsyncd，导致 AI 直取晚到、整轮回退 Dropbox。AI 接收只写
# 独立的 payload/prefetch 目录，与 oc/zc 传输无写冲突，因此提前并行是安全的。
if [ -f "$here/ai-payload-fetch.sh" ]; then
  setsid nohup bash "$here/ai-payload-fetch.sh" "${OLD_TS_IP}" "${AI_BACKEND_PREFERRED:-}" \
    >/dev/null 2>&1 < /dev/null &
  disown 2>/dev/null || true
  echo "🚀 [takeover] AI 整包后台直取已提前启动（与 oc/zc 增量同步并行）"
fi

# ── 4. 增量直传（oc ∥ zc 两路并行；基座是 ≤20min 前的周期包，实际传的是 delta）──
handoff_put "$HANDOFF_NEW_REMOTE" "$(handoff_new_json rsync_started)"
# 2026-11-11 二次实证（推翻上一条误判）：**排除 cli/rollout，安全**。
# 主人反证：「zcode.tar.gz 不含 rollout 却每轮都能正确恢复」→ 会话必有另一真源。
# 实查 cli/db/db.sqlite：session 表含本次对话 sess_7ccf5eb2（标题「优化 openclaw
# 与 AI 网关启停时长」），该 session 有 message 997 行 / part 2890 行，
# message.data = {"role":"assistant",…}、part.data = {"type":"tool",…}，即完整会话正文。
# rollout 的 model-io-*.jsonl 只是每次模型请求的**输入快照**（每请求重放全量历史
# 才涨到 2.8GB），属冗余观测转储。周期归档包剔除它仍能恢复，正因真源是 db.sqlite。
# 结论：交接也排除，既零丢失，又省掉 6.83GB 全量重传（实测 speedup 仅 1.19）。
_zc_rc=0
# 2026-11-11：zc 通道保留 zstd 压缩（对剩余 JSONL/日志类文件仍有增益，
# 实测 zstd -1 压缩比 2.8x、吞吐 320MB/s，CPU 不会成为瓶颈）。排除 rollout 后
# 传输量降一个数量级，压缩不再是关键路径，但留着无害。
# 代价：两端都是 ubuntu-latest 的 rsync 3.4.x，协议一致；不支持时 rsync 会报错，
# 由 timeout/失败分支兜底（交接回退传统路径，零丢失不变）。
# 2026-11-20：780 → 540，与 oc 通道同口径 —— 两条通道是并行的，交接总时长取
# max(oc, zc)，只收 oc 的话 zc 仍能把交接拖出旧轮的 600s serving 窗口。
( timeout 540 rsync -a --delete --timeout=60 --stats \
    --exclude 'cli/rollout/**' \
    --compress --compress-choice=zstd --compress-level=1 \
    rsync://"${OLD_TS_IP}:${HANDOFF_RSYNC_PORT}"/zc/ "$HOME/.zcode/" 2>&1 \
  | tail -n 4; exit "${PIPESTATUS[0]}" ) > /tmp/handoff-rsync-zc.log 2>&1 & _zc_pid=$!
_rs_t0=$(date +%s)
# 2026-11-15：rsync rc=24（"some files vanished before they could be transferred"）
# 对活跃树是**正常**语义 —— 源目录里的日志/临时文件在扫描与传输之间被删。
# 旧代码把所有非 0 都当失败：run 43678802340 就因 zc rc=24 自我取消，交接白失败一次。
# 现在 0/24 都放行（24 记警告），真正的错误（23/超时 124 等）仍 abort。
_oc_rc=0
# 2026-11-20：780 → 540。旧轮等 serving 的上限是 600s（protocol.sh
# HANDOFF_SERVING_WAIT_SEC），780 比它还长 —— rsync 在 600–780s 之间「成功」时，
# 旧轮已经回退传统收尾，takeover 下面那道 handing_over 复核必然把成果丢掉
#（白等 4 分钟才 abort）。超时收到 540s 让「rsync 成功」恒等于「仍在旧轮窗口内」；
# 正常量 275–280s，对齐排除清单后会更短，540s 仍有 ~2x 余量。
timeout 540 rsync -a --delete --exclude-from="$EXCLUDES" --timeout=60 --stats \
  rsync://"${OLD_TS_IP}:${HANDOFF_RSYNC_PORT}"/oc/ "$HOME/.openclaw/" > /tmp/handoff-rsync-oc.log 2>&1 || _oc_rc=$?
case "$_oc_rc" in
  0) ;;
  24) echo "⚠️ [takeover] openclaw rsync rc=24（部分文件传输中消失，活跃树正常现象）" ;;
  *)
    wait "$_zc_pid" 2>/dev/null || true
    # 2026-11-20：超时(124)时日志里没有任何 --stats 收尾行，tail -3 只能拿到
    # rsync 的两行 SIGTERM 报错 —— 看不到「传了多少 / 卡在哪」。放宽到 20 行，
    # 并带上已落盘的树大小，供事后判「数据大」还是「链路慢」。
    _oc_partial=$(du -sm "$HOME/.openclaw" 2>/dev/null | cut -f1 || true)
    abort_takeover "openclaw 增量 rsync 失败 rc=$_oc_rc（已落盘 ${_oc_partial:-?}MB，日志 $(tail -n 20 /tmp/handoff-rsync-oc.log 2>/dev/null | tr '\n' ' ')）"
    ;;
esac
wait "$_zc_pid" || _zc_rc=$?
_rs_t1=$(date +%s)
_rs_bytes=$(awk -F': ' '/^Total transferred file size/{gsub(/,/,"",$2); print $2+0}' /tmp/handoff-rsync-oc.log 2>/dev/null | head -1)
_rs_bytes="${_rs_bytes:-0}"
_rs_sec=$(( _rs_t1 - _rs_t0 )); [ "$_rs_sec" -gt 0 ] || _rs_sec=1
echo "📊 [takeover] oc rsync: $(grep -E 'Number of regular files transferred' /tmp/handoff-rsync-oc.log 2>/dev/null | tr '\n' ' ')"
# 吞吐是「真实下线时长」的唯一未知量：每次交接都记下来，用于校准生产预期
echo "📊 [takeover] oc 传输量 $(( _rs_bytes / 1048576 ))MB / ${_rs_sec}s = $(( _rs_bytes / 1048576 / _rs_sec ))MB/s"
echo "📊 [takeover] zc rsync: $(grep -E 'total transferred file size|Number of regular files transferred' /tmp/handoff-rsync-zc.log 2>/dev/null | tr '\n' ' ')"
case "$_zc_rc" in
  0) ;;
  # 同上：zcode 目录里 rollout/日志/临时文件持续增删，rc=24 不代表数据缺失。
  # 真源 db.sqlite 已由 cutover checkpoint、下面还有 quick_check 兜底。
  24) echo "⚠️ [takeover] zcode rsync rc=24（部分文件传输中消失，活跃树正常现象）" ;;
  *)  abort_takeover "zcode 增量 rsync 失败 rc=$_zc_rc（$(tail -n 3 /tmp/handoff-rsync-zc.log 2>/dev/null | tr '\n' ' ')）" ;;
esac
# 零丢失兜底：无论 rc 如何，真源库必须落到继任者盘上
[ -s "$HOME/.zcode/cli/db/db.sqlite" ] || abort_takeover "zcode 真源库缺失（cli/db/db.sqlite）"

# ── 5. 一致性校验：主 state 库 inline 快查（其余 agent 库由 serving 侧后台查）──
_qc="$(timeout 60 sqlite3 "$HOME/.openclaw/state/openclaw.sqlite" 'PRAGMA quick_check;' 2>&1 | head -n 1 || true)"
[ "$_qc" = "ok" ] || abort_takeover "state/openclaw.sqlite quick_check 异常（${_qc:-<无输出>}）"

# 2026-11-10 窗口收口：rsync 慢于旧轮的 serving 等待上限（默认 10min）时，旧轮可能已经 abort 并回退传统
# 收尾（归档 + Trigger next）。此刻若还照原始计划起服务，就会出现「继任者 + 旧轮接力
# 起来的新 run」双服。故在宣布 rsync_done 前再核一次交出状态：只有仍是 handing_over
# 才允许上线；aborted/archives_done/handoff_done 一律放弃。
_st_final="$(handoff_old_state "${HANDOFF_OF}")"
if [ "$_st_final" != "handing_over" ]; then
  abort_takeover "rsync 完成后发现旧轮已回退（state=${_st_final:-<无标记>}），放弃上线避免双服"
fi

handoff_put "$HANDOFF_NEW_REMOTE" "$(handoff_new_json rsync_done)"
echo "✅ [takeover] 增量已同步并校验（rsync_done）—— 后续步骤用同步后的状态启动服务"
exit 0
