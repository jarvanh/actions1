#!/bin/bash
# ===== OpenList 同步工具 — 跨 run 传输趋势（P0 可见化）=====
# 回答"照现在的速度，还要多久传完"。此前该问题没有数据支撑:
#   每轮 run 实际净传多少、全量还剩多少、速率趋势如何，全部散落在
#   单次 Telegram 消息里且跨 run 不可比（2026-09-08 评估: 实测有效吞吐
#   ~40KiB/s 量级，但"剩余量"从未被测量过，无法判断全量收敛时间）。
#
# 机制:
#   - 预览 pass 结束后，同步 step 调 trend_capture_remaining 把全量
#     "未传量"（PREVIEW_PENDING_MAP 合计）落本地文件
#     （skip_preview=true 时该文件不存在 = 本轮剩余未知，历史样本兜底）
#   - 每次实际传输完成后，_sync_task_finalize / 最终完整同步尾部调
#     trend_record_transferred 把净传字节追加到本地日志
#     （只记"本调用内 sync_with_logging 真正跑过"的路径，子目录聚合/
#     预览/跳过不计，各项相加即本轮真实净传，无重复计数）
#   - 收尾 step（always()，被取消的 run 也执行）调 trend_record_and_notify:
#     追加 {时间戳, run_id, 触发, 历时, 净传, 剩余} 到
#     ${TREND_FILE}（默认 Dropbox）并回传（随收尾既有的
#     sync_state → dropbox 镜像自动获得外置副本），
#     然后发送 "📈 同步趋势" 通知（近 N 轮净传速率 + 剩余 + 预计清零）
#
# 并发口径: trend.jsonl 的读-改-写依赖 workflow 级 concurrency 单例
# （openlist-singleton）；下载彻底失败时放弃回传只发通知（宁丢一条样本，
# 不覆盖历史——与 sync_marker 的"避免过期副本覆盖远端"同一原则）。
# 依赖: utils.sh (format_bytes), telegram.sh (send_telegram_message),
#       tg_notify.sh (tg_add_*), rclone, python3
# 加载位置: load_all.sh L3 层（先于 task_preview/task_engine 引用其文件路径）

TREND_FILE="${TREND_FILE:-dropbox:self-hosted/openlist/trend.jsonl}"
TREND_MAX_ENTRIES="60"          # jsonl 最多保留条数（防无限增长）
TREND_SUMMARY_ROUNDS="5"        # 速率计算取最近 N 轮
TREND_REMAINING_FILE="/tmp/ol_trend_remaining.txt"
TREND_TRANSFERRED_LOG="/tmp/ol_trend_transferred.log"
TREND_START_TS_FILE="/tmp/ol_trend_start_ts"
TREND_TARGET_BYTES_FILE="/tmp/ol_trend_target_bytes.json"   # 本轮收尾时目标端各挂载字节快照

# 同步 step 开始时调用（收尾算历时用）
trend_capture_start() {
  date +%s > "$TREND_START_TS_FILE" 2>/dev/null || true
  : > /tmp/ol_round_dest_bytes.tsv 2>/dev/null || true
}

# 每次实际传输完成后调用（bytes；并行 worker 单行 echo 追加，O_APPEND 原子）
trend_record_transferred() {
  [[ "${1:-}" =~ ^[0-9]+$ ]] || return 0
  [ "$1" -gt 0 ] || return 0
  echo "$1" >> "$TREND_TRANSFERRED_LOG" 2>/dev/null || true
}

# 预览 pass 结束后调用: 全量未传量 = PREVIEW_PENDING_MAP 各对 bytes 合计
# （与预览通知"合计预估待同步"同口径，零额外列举）
# 任一源端列举失败 → 本轮 remaining 记 unknown（不参与求和、jsonl 写 null）:
#   源端失败时该对的待同步量是"未知"而非 0，把它按 0 加进合计会让曲线出现
#   假进展（实测单轮假降 2.49TB，见 2026-09-13 评估）。宁可本轮没有剩余量
#   数据点，也不要一个方向错、数量级还错的数字。
trend_capture_remaining() {
  if [ "${PREVIEW_FAIL_SRC_PAIRS:-0}" -gt 0 ]; then
    echo "⚠️ ${PREVIEW_FAIL_SRC_PAIRS} 个同步对源端列举失败，本轮剩余量记为未知（不写入趋势）"
    echo "unknown" > "$TREND_REMAINING_FILE" 2>/dev/null || true
    return 0
  fi
  local _sum=0 _v _n=0
  if declare -p PREVIEW_PENDING_MAP >/dev/null 2>&1; then
    # 空 map = 根本没跑预览（skip_preview 的"仅注册"模式，或预览整段失败）。
    # 此时写 0 会让趋势显示"剩余量清零"——最危险的假信号（看起来像同步完成），
    # 必须按未知处理。
    _n=${#PREVIEW_PENDING_MAP[@]}
    for _v in "${PREVIEW_PENDING_MAP[@]}"; do
      [[ "$_v" =~ ^[0-9]+ ]] && _sum=$((_sum + ${_v%% *}))
    done
  fi
  if [ "$_n" -eq 0 ]; then
    # 回退（2026-12-09）: 主同步默认 skip_preview=true（预览 ~36min/轮会阻塞同步），
    # 主指标改由独立 workflow `openlist-preview` 定期产出并写 dropbox。这里读到就用，
    # 读不到才记 unknown —— 不能因为本地没跑预览就让主指标整轮缺失。
    local _fb_json _fb_sum
    if _fb_json=$(rclone cat dropbox:self-hosted/openlist/preview_remaining.json 2>/dev/null) \
       && [ -n "$_fb_json" ]; then
      _fb_sum=$(printf '%s' "$_fb_json" | python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: d={}
print(sum(int(p.get("pending_bytes",0) or 0) for p in (d.get("pairs") or [])))' 2>/dev/null)
      _fb_unk=$(printf '%s' "$_fb_json" | python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: d={}
print(int(d.get("unknown_pairs",0) or 0))' 2>/dev/null)
      if [[ "$_fb_sum" =~ ^[0-9]+$ ]]; then
        echo "$_fb_sum" > "$TREND_REMAINING_FILE" 2>/dev/null || true
        echo "主指标: 本地未跑预览，回退独立 preview 结果 remaining=${_fb_sum} 字节"
        [ "${_fb_unk:-0}" -gt 0 ] && echo "⚠️ ${_fb_unk} 个同步对列举未知（已单列，不入 remaining；remaining 只含可比对）"
        return 0
      fi
    fi
    echo "⚠️ 无预览数据（skip_preview 且独立 preview 未产出），本轮剩余量记为未知"
    echo "unknown" > "$TREND_REMAINING_FILE" 2>/dev/null || true
    return 0
  fi
  echo "$_sum" > "$TREND_REMAINING_FILE" 2>/dev/null || true
}

# 收尾时汇总目标端字节快照（落盘量口径: 与上一轮快照逐同步对求差）
# 为什么: trend 里 transferred_bytes 是 rclone 进度口径/上界（含重试与失败字节），
#   不等于目标端真实落盘。save_sync_marker 每对同步后本就会跑一次
#   `rclone size dest_path --json`（真值），顺手把 dest_bytes 记到
#   /tmp/ol_round_dest_bytes.tsv；这里只做聚合（零额外列举），
#   trend_record_and_notify 再与上一轮 dest_mount_bytes 逐对求差得到 landed_bytes。
# 只保留 SYNC_TASK_REGISTRY 里的顶层同步对路径，过滤子目录 marker 防重复计数。
trend_capture_target_bytes() {
  local tsv="/tmp/ol_round_dest_bytes.tsv"
  local out="$TREND_TARGET_BYTES_FILE"
  if [ ! -s "$tsv" ]; then
    echo "目标端落盘量: 本轮无 marker size 采样（$tsv 空/不存在）→ 本轮 landed 记为未知"
    : > "$out"
    return 0
  fi
  local _allowed="/tmp/ol_pair_dests.txt"
  : > "$_allowed"
  local _e _dst
  if declare -p SYNC_TASK_REGISTRY >/dev/null 2>&1; then
    for _e in "${SYNC_TASK_REGISTRY[@]}"; do
      IFS='|' read -r _ _ _dst _ _ <<< "$_e"
      [[ "$_dst" == openlist:* ]] && echo "$_dst" >> "$_allowed"
    done
  fi
  python3 - "$tsv" "$out" "$_allowed" <<'PYEOF'
import json, sys
tsv, out, allowed_file = sys.argv[1], sys.argv[2], sys.argv[3]
allowed = set()
try:
    allowed = {l.strip() for l in open(allowed_file) if l.strip()}
except Exception:
    allowed = set()
seen = {}
for line in open(tsv, errors='replace'):
    parts = line.rstrip('\n').split('\t')
    if len(parts) < 2: continue
    dest, b = parts[0], parts[1]
    try: b = int(b)
    except Exception: continue
    if not dest or dest == '.': continue
    if allowed and dest not in allowed:
        skipped = locals().get("skipped", 0) + 1
        continue   # 子目录 marker 不重复计入
    seen[dest] = b  # 同一 dest 多次采样取最后一次（最新）
json.dump(seen, open(out, 'w'), ensure_ascii=False, separators=(',', ':'))
print(f"目标端字节快照(本轮实测): {len(seen)} 个同步对，合计 {sum(seen.values())} B")
if not seen:
    # 2026-12-31: 只写子目录 marker 的轮次（无顶层对采样）会让 landed 恒 null。
    #   把"被过滤掉多少行"说出来，便于区分「没采样」与「采样了但都是子目录」。
    print("  ↳ 无顶层同步对采样: 本轮 tsv 有行但全被子目录过滤（landed 记 null）")
PYEOF
}

# 收尾时调用: 记录本次 run 并发送趋势通知
# 用法: trend_record_and_notify <run_id> <trigger>
trend_record_and_notify() {
  local run_id="${1:-unknown}" trigger="${2:-manual}"
  local _start_ts _now _duration _transferred=0 _remaining=""

  _start_ts=$(cat "$TREND_START_TS_FILE" 2>/dev/null || echo 0)
  [[ "$_start_ts" =~ ^[0-9]+$ ]] || _start_ts=0
  _now=$(date +%s)
  _duration=$((_now - _start_ts))
  [ "$_duration" -lt 0 ] && _duration=0

  if [ -f "$TREND_TRANSFERRED_LOG" ]; then
    _transferred=$(awk '{s+=$1} END{printf "%d", s+0}' "$TREND_TRANSFERRED_LOG" 2>/dev/null || echo 0)
  fi
  [[ "$_transferred" =~ ^[0-9]+$ ]] || _transferred=0

  if [ -f "$TREND_REMAINING_FILE" ]; then
    _remaining=$(head -1 "$TREND_REMAINING_FILE" 2>/dev/null)
  fi
  [[ "$_remaining" =~ ^[0-9]+$ ]] || _remaining=""

  # 读-改-写 trend.jsonl。三种情形分开处理:
  #   a) 远端不存在（首次启用）→ 全新创建，直接上传
  #   b) 远端存在且读取成功 → 追加后回传
  #   c) 远端存在但读取失败（网络抖动，重试一次后仍失败）→ 放弃回传只发
  #      通知（宁丢一条样本，不用 1 条记录覆盖历史——与 sync_marker 的
  #      "避免过期副本覆盖远端"同一原则）
  # lsf 本身失败（网络不可达）按"存在"处理走保护路径
  local _local="/tmp/ol_trend.jsonl" _dl_ok=0 _remote_exists=0 _lsf_out
  if _lsf_out=$(rclone lsf "$(dirname "$TREND_FILE")" 2>/dev/null); then
    echo "$_lsf_out" | grep -qxF "$(basename "$TREND_FILE")" && _remote_exists=1
  else
    _remote_exists=1
  fi
  if [ "$_remote_exists" = "1" ]; then
    rclone cat "$TREND_FILE" > "$_local" 2>/dev/null && _dl_ok=1
    if [ "$_dl_ok" = "0" ]; then
      : > "$_local"
      sleep 3
      rclone cat "$TREND_FILE" > "$_local" 2>/dev/null && _dl_ok=1
    fi
  else
    : > "$_local"
  fi

  # 文件口径的"剩余"（2026-10-21 加）: skip_preview 轮 remaining_bytes 恒 null，
  # 趋势里只剩"传了多少"看不到"还差多少"。修复管线的 ROUND_MISSING / ROUND_FIXED_OK
  # （/tmp/ol_round_stats.env，收尾 step 已加载）给出文件数口径。非法值归零。
  local _miss_files="${ROUND_MISSING:-0}" _fix_files="${ROUND_FIXED_OK:-0}"
  # 同步对完成度（2026-11-25 加）: 「传了多少字节」回答不了「同步完没完」——
  #   真正的完成判据是同步对写成了 marker（目标端文件数已达源端）。该计数由
  #   task_engine.sh 的并行汇总落 /tmp/ol_pair_stats.env；串行或未产出时写 null，
  #   读侧（_trend_send_summary 的 python）用 .get() 兜底，历史样本不受影响。
  local _pairs_total="" _pairs_synced=""
  if [ -f /tmp/ol_pair_stats.env ]; then
    _pairs_total=$(sed -n 's/^PAIRS_TOTAL=//p' /tmp/ol_pair_stats.env 2>/dev/null | head -1)
    _pairs_synced=$(sed -n 's/^PAIRS_SYNCED=//p' /tmp/ol_pair_stats.env 2>/dev/null | head -1)
  fi
  [[ "$_pairs_total" =~ ^[0-9]+$ ]] || _pairs_total=""
  [[ "$_pairs_synced" =~ ^[0-9]+$ ]] || _pairs_synced=""
  [[ "$_miss_files" =~ ^[0-9]+$ ]] || _miss_files=0
  [[ "$_fix_files" =~ ^[0-9]+$ ]] || _fix_files=0
  # 落盘量口径（2026-12-31 加）: transferred_bytes 是 rclone 进度/上界口径
  #   （可能含重试/失败字节），不等于目标端真实增量。dest_mount_bytes 是本轮
  #   收尾 trend_capture_target_bytes 用 rclone size 量到的各挂载总字节；
  #   landed_bytes = 与上一轮 trend 的逐挂载差值（两轮都测到的挂载才计入，
  #   不猜未知；旧样本没有 dest_mount_bytes 时 landed_bytes 写 null）。
  # 落盘量口径2（2027-01-01 主人定）: 预览快照序列 preview_dest_history.jsonl。
  #   per-pair 采样（dest_mount_bytes）只在顶层 marker 写入轮才有；预览快照每次
  #   预览都有 ⇒ 拿它填 dest_total_bytes，landed = 与上一轮 trend 的 dest_total 差。
  local _pdh="/tmp/ol_preview_dest_history.jsonl"
  rclone cat "$(dirname "$TREND_FILE")/preview_dest_history.jsonl" > "$_pdh" 2>/dev/null || : > "$_pdh"
  python3 - "$_local" "$TREND_TARGET_BYTES_FILE" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    "$run_id" "$trigger" "$_duration" "$_transferred" "${_remaining:-}" \
    "$_miss_files" "$_fix_files" "${_pairs_total:-}" "${_pairs_synced:-}" "$_pdh" <<'PYEOF'
import json, sys, os
(local, tbf, ts, run_id, trigger, duration, transferred, remaining,
 miss, fixed, ptot, psync, pdh) = sys.argv[1:14]
def num(x, cast=int):
    x = (x or "").strip()
    return cast(x) if x and x.lstrip('-').isdigit() else None
cur = {}
try:
    cur = json.load(open(tbf))
    if not isinstance(cur, dict): cur = {}
except Exception:
    cur = {}
prev = {}
try:
    lines = [l for l in open(local) if l.strip()]
    if lines:
        prev = json.loads(lines[-1]).get('dest_mount_bytes') or {}
except Exception:
    prev = {}
if not isinstance(prev, dict): prev = {}
merged = dict(prev)
merged.update(cur)
dest_total = sum(merged.values()) if merged else None
dest_src = "mount" if merged else None
landed = None
if cur and prev:
    common = [k for k in cur if k in prev]
    if common:
        landed = sum(max(0, cur[k] - prev[k]) for k in common)
# 预览快照兜底（2027-01-01 口径）: 顶层 marker 采样缺席（landed 恒 null）时，
#   用最近一次预览的 dest_total_bytes 填 dest_total，并和上一轮 trend 的
#   dest_total_bytes 求差当 landed（max(0,·) —— 清理/删除会让它变小）。
pv = None
try:
    plines = [l for l in open(pdh) if l.strip()]
    if plines:
        pv = json.loads(plines[-1])
except Exception:
    pv = None
pv_dest = pv.get("dest_total_bytes") if isinstance(pv, dict) else None
pv_ts = pv.get("ts") if isinstance(pv, dict) else None
if dest_total is None and isinstance(pv_dest, int):
    dest_total = pv_dest
    dest_src = "preview"
prev_rec = {}
try:
    pl2 = [l for l in open(local) if l.strip()]
    if pl2:
        prev_rec = json.loads(pl2[-1])
except Exception:
    prev_rec = {}
if landed is None and dest_total is not None and isinstance(prev_rec.get("dest_total_bytes"), int):
    landed = max(0, dest_total - prev_rec["dest_total_bytes"])
tr_int = num(transferred) or 0
landed_rate = round(landed / tr_int, 4) if (landed is not None and tr_int > 0) else None
rec = {
    "ts": ts, "run_id": run_id, "trigger": trigger,
    "duration_s": num(duration) or 0,
    "transferred_bytes": num(transferred) or 0,
    "remaining_bytes": num(remaining),
    "missing_files": num(miss) or 0,
    "fixed_files": num(fixed) or 0,
    "pairs_total": num(ptot),
    "pairs_synced": num(psync),
    "dest_total_bytes": dest_total,
    "dest_total_source": dest_src,
    "preview_dest_ts": pv_ts,
    "landed_bytes": landed,
    "landed_rate": landed_rate,
    "dest_mount_bytes": merged,
}
with open(local, "a") as f:
    f.write(json.dumps(rec, ensure_ascii=False, separators=(",", ":")) + "\n")
PYEOF

  # 回传保护: 远端存在但读取彻底失败 → 宁可丢弃本次样本，也不让 copyto
  # 用本地残缺内容覆盖远端全部历史（情形 c）
  if [ "$_remote_exists" = "1" ] && [ "$_dl_ok" = "0" ]; then
    echo "⚠️ trend.jsonl 下载失败，跳过回传（防历史覆盖），仅发通知"
    _trend_send_summary "$_local"
    return 0
  fi
  tail -n "$TREND_MAX_ENTRIES" "$_local" > "$_local.t" 2>/dev/null && mv "$_local.t" "$_local"
  rclone copyto "$_local" "$TREND_FILE" 2>/dev/null \
    || echo "⚠️ trend.jsonl 回传失败（趋势通知仍按已下载数据展示）"
  _trend_send_summary "$_local"
}

# 通知内时长一律中文形态（规范 · 时长 五层，禁英文紧凑格式 2h15m；
# 紧凑写法只留在 RESULT_JSON/日志，不进通知）。正文耗时复用真源
# tg_format_duration，不再自造第四份三段式实现。

_trend_send_summary() {
  local _local="$1" _py_out
  _py_out=$(python3 - "$_local" "$TREND_SUMMARY_ROUNDS" <<'PYEOF' 2>/dev/null
import json, sys, datetime
path, rounds = sys.argv[1], int(sys.argv[2])
entries = []
try:
    with open(path) as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                entries.append(json.loads(line))
            except Exception:
                pass
except Exception:
    pass

def ts(e):
    try:
        return datetime.datetime.fromisoformat(e["ts"].replace("Z", "+00:00")).timestamp()
    except Exception:
        return 0.0

entries.sort(key=ts)
recent = entries[-rounds:] if entries else []
tot_tr = sum(e.get("transferred_bytes") or 0 for e in recent)
tot_du = sum(e.get("duration_s") or 0 for e in recent)
rate = (tot_tr / tot_du * 3600.0) if tot_du > 0 else 0.0
rem = None
for e in reversed(entries):
    if e.get("remaining_bytes") is not None:
        rem = int(e["remaining_bytes"])
        break
eta_minutes = int(round(rem / rate * 60)) if (rem is not None and rate > 0) else None
cur = entries[-1] if entries else {}
print("rounds=%d" % len(recent))
print("this_transferred=%d" % (cur.get("transferred_bytes") or 0))
print("this_landed=%s" % (cur.get("landed_bytes") if cur.get("landed_bytes") is not None else ""))
print("this_dest_total=%s" % (cur.get("dest_total_bytes") if cur.get("dest_total_bytes") is not None else ""))
print("this_duration=%d" % (cur.get("duration_s") or 0))
print("rate_per_hour=%.1f" % rate)
print("remaining=%s" % (rem if rem is not None else ""))
print("eta_minutes=%s" % (eta_minutes if eta_minutes is not None else ""))
print("history=%d" % len(entries))
print("miss_files=%d" % (cur.get("missing_files") or 0))
print("pairs_total=%s" % (cur.get("pairs_total") if cur.get("pairs_total") is not None else ""))
print("pairs_synced=%s" % (cur.get("pairs_synced") if cur.get("pairs_synced") is not None else ""))
print("fix_files=%d" % (cur.get("fixed_files") or 0))
PYEOF
) || _py_out=""

  local _rounds=0 _this_tr=0 _this_du=0 _rate=0 _rem="" _eta="" _hist=0 _k _v _pairs_tot="" _pairs_syn=""
  local _miss_files=0 _fix_files=0 _this_landed="" _this_dest_total=""
  while IFS='=' read -r _k _v; do
    case "$_k" in
      rounds)           _rounds=$_v ;;
      this_transferred) _this_tr=$_v ;;
      this_landed)      _this_landed=$_v ;;
      this_dest_total)  _this_dest_total=$_v ;;
      this_duration)    _this_du=$_v ;;
      rate_per_hour)    _rate=$_v ;;
      remaining)        _rem=$_v ;;
      eta_minutes)      _eta=$_v ;;
      history)          _hist=$_v ;;
      miss_files)       _miss_files=$_v ;;
      fix_files)        _fix_files=$_v ;;
      pairs_total)      _pairs_tot=$_v ;;
      pairs_synced)     _pairs_syn=$_v ;;
    esac
  done <<< "$_py_out"
  [[ "$_rounds" =~ ^[0-9]+$ ]] || _rounds=0
  [[ "$_rate" =~ ^[0-9.]+$ ]] || _rate=0
  [[ "$_miss_files" =~ ^[0-9]+$ ]] || _miss_files=0
  [[ "$_fix_files" =~ ^[0-9]+$ ]] || _fix_files=0

  local msg=""
  tg_add_title msg "📈 同步趋势"
  tg_add_section msg "📊 本轮"
  tg_add_kv msg "传输（rclone 口径）" "$(format_bytes "$_this_tr")"
  if [[ "$_this_landed" =~ ^[0-9]+$ ]]; then
    tg_add_kv msg "落盘（目标端增量）" "$(format_bytes "$_this_landed")"
  fi
  if [[ "$_this_dest_total" =~ ^[0-9]+$ ]]; then
    tg_add_kv msg "目标端现有总计" "$(format_bytes "$_this_dest_total")"
  fi
  # 时长走真源三段式（规范 · 时长：已发生时长用 tg_format_duration）
  tg_add_kv msg "历时" "$(tg_format_duration "$_this_du")"
  # 文件口径（字节口径不可得时唯一的"还差多少"线索）
  tg_add_kv msg "缺失 / 修复成功（文件）" "${_miss_files} / ${_fix_files}"
  # 同步对完成度（2026-11-25 加）: 「同步完没完」的直接答案 —— 写成 marker 的对数。
  #   串行模式/旧版本 run 无此数据时整行不出现（不打印未知占位，避免噪声）。
  if [[ "$_pairs_tot" =~ ^[0-9]+$ ]] && [[ "$_pairs_syn" =~ ^[0-9]+$ ]]; then
    tg_add_kv msg "同步对完成度" "${_pairs_syn}/${_pairs_tot} 个已同步完成"
  fi
  if [ "$_rounds" -gt 1 ]; then
    tg_add_section msg "🧮 近 ${_rounds} 轮"
    tg_add_kv msg "平均净传速率" "$(format_bytes "${_rate%.*}") / 小时"
    if [ -n "$_rem" ]; then
      tg_add_kv msg "剩余未传" "$(format_bytes "$_rem")"
      if [ -n "$_eta" ] && [ "$_eta" -ge 0 ] 2>/dev/null; then
        # ETA 按时长五层渲染：≥60 分钟 → 约 X 小时 Y 分，否则 → 约 X 分钟
        if [ "$_eta" -ge 60 ]; then
          tg_add_kv msg "预计清零" "约 $((_eta / 60)) 小时 $((_eta % 60)) 分（按近 ${_rounds} 轮速率，含跳过等待）"
        else
          tg_add_kv msg "预计清零" "约 ${_eta} 分钟（按近 ${_rounds} 轮速率，含跳过等待）"
        fi
      fi
    else
      # 说明/备注走 tg_add_note（规范 · 说明段）：tg_add_block 只接已含标签的片段
      tg_add_note msg "剩余未传未知（近期 run 未启用预览，无法估算清零时间）；文件口径见上方「缺失 / 修复成功」"
    fi
  fi
  # 每轮必报 5 项（2026-12-09）: 数据由 round_report_collect 落盘
  round_report_add_to_msg msg
  tg_add_footer msg
  send_telegram_message "$msg"
}
