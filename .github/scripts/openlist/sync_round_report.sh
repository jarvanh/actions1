#!/bin/bash
# ===== OpenList 同步 — 每轮必报 5 项（2026-12-09）=====
#
# 为什么单列一个脚本:
#   用户把「每轮必须报告」写成 5 项固定口径（①marker 写入 ②缺口对比 ③熔断 TTL
#   ④错误类型分布 ⑤目标端现有增量）。这些数据分散在三个地方——预览 pass 的
#   内存 map（只在同步 step 可见）、marker 目录（远端）、当轮日志——跨 step 不可见，
#   必须在同步 step 里先落盘，收尾再汇总。散落在 openlist.yml 里内联两段 bash
#   会让步骤定义膨胀到不可读，也会让回归测试无法 stub。
#
# 两段式:
#   round_report_capture  —— 同步 step 内调用。把 PREVIEW_PENDING_MAP /
#                            PREVIEW_DEST_TOTAL_MAP 按后端根汇总落盘
#                            （内存 map 一旦离开该 shell 就没了）。
#   round_report_emit     —— 收尾 step 调用。读落盘 + marker + 日志，输出 5 项。
#
# 口径约定（与用户定义逐条对应）:
#   ① 每个后端写入哪些 marker：以 dest_path 归后端根，报「marker 数 / 带
#      last_success 的 marker 数 / 最新 mtime」
#   ② 缺口 = 预览实测（PREVIEW_PENDING_MAP 字节）为主，与上一轮 trend.jsonl
#      的剩余量比增/减；marker 口径（无 last_success 的 marker 数）作辅助
#   ③ 熔断：本轮被跳过的后端 + 剩余 TTL + 弱证据 streak
#   ④ 错误类型：逐文件口径归类 500 unchunked / 409 / 403 / 1001 / 5xx / 其他
#   ⑤ 目标端现有：PREVIEW_DEST_TOTAL_MAP 字节，与上一轮比增量

# 不在顶层开 set -u: 本文件会被 load_all.sh 全局 source，顶层 set -u 会把
# 其他脚本里的裸变量读取放大成整轮致命（2026-12-10: TASK_PREVIEW_ONLY）。
# 需要严格模式的函数自行用 local 与显式判空。

ROUND_GAP_FILE="/tmp/ol_round_gap.tsv"        # 后端根 	 待传字节 	 待传文件 	 目标端字节 	 目标端文件
ROUND_ERR_FILE="/tmp/ol_round_err.txt"        # 归类后的错误计数（key 	 count）
ROUND_ERR_MATRIX_FILE="/tmp/ol_round_err_matrix.tsv"  # 后端 	 类型 	 count
ROUND_REPORT_LOG="/tmp/ol_round_report.txt"

# 后端根：openlist:xxxCrypt/0/... -> openlist:xxxCrypt；gd:0 -> gd:0
_round_backend_root() {
  local d="${1:-}"
  case "$d" in
    openlist:*) printf '%s' "${d%%/*}" ;;
    gd:*)       printf '%s' "${d%%/*}" ;;
    *)          printf '%s' "${d%%/*}" ;;
  esac
}

# ---------- 段一：同步 step 内落盘 ----------
round_report_capture() {
  : > "$ROUND_GAP_FILE" 2>/dev/null || true
  declare -A _pend_b=() _pend_c=() _dest_b=() _dest_c=()
  local _k _v _task _dp _root _bytes _cnt

  if declare -p PREVIEW_PENDING_MAP >/dev/null 2>&1; then
    for _k in "${!PREVIEW_PENDING_MAP[@]}"; do
      _v="${PREVIEW_PENDING_MAP[$_k]}"
      _task="${_k%%|*}"; _dp="${_k#*|}"
      _root=$(_round_backend_root "$_dp")
      _bytes="${_v%% *}"; _cnt="${_v##* }"
      [[ "$_bytes" =~ ^[0-9]+$ ]] || continue   # unknown 不计入
      [[ "$_cnt"   =~ ^[0-9]+$ ]] || _cnt=0
      _pend_b[$_root]=$(( ${_pend_b[$_root]:-0} + _bytes ))
      _pend_c[$_root]=$(( ${_pend_c[$_root]:-0} + _cnt ))
    done
  fi

  if declare -p PREVIEW_DEST_TOTAL_MAP >/dev/null 2>&1; then
    for _k in "${!PREVIEW_DEST_TOTAL_MAP[@]}"; do
      _v="${PREVIEW_DEST_TOTAL_MAP[$_k]}"
      _dp="${_k#*|}"
      _root=$(_round_backend_root "$_dp")
      _bytes="${_v%% *}"; _cnt="${_v##* }"
      [[ "$_bytes" =~ ^[0-9]+$ ]] || continue
      [[ "$_cnt"   =~ ^[0-9]+$ ]] || _cnt=0
      _dest_b[$_root]=$(( ${_dest_b[$_root]:-0} + _bytes ))
      _dest_c[$_root]=$(( ${_dest_c[$_root]:-0} + _cnt ))
    done
  fi

  local _all="${!_pend_b[@]} ${!_dest_b[@]}"
  local -A _seen=()
  for _root in $_all; do
    [ -n "${_seen[$_root]:-}" ] && continue
    _seen[$_root]=1
    printf '%s\t%s\t%s\t%s\t%s\n' \
      "$_root" \
      "${_pend_b[$_root]:-0}" "${_pend_c[$_root]:-0}" \
      "${_dest_b[$_root]:-0}" "${_dest_c[$_root]:-0}" >> "$ROUND_GAP_FILE"
  done
  echo "每轮报告: 缺口/目标端现有已落盘 ${#_seen[@]} 个后端 -> $ROUND_GAP_FILE"
}

# ---------- 段二：错误类型归类 ----------
# 输入: 当轮日志文件列表（参数）。输出:
#   ROUND_ERR_FILE         类型 → count（全体合计，向后兼容）
#   ROUND_ERR_MATRIX_FILE  后端 → 类型 → count（新目标 ④「后端×类型」矩阵）
round_report_classify_errors() {
  : > "$ROUND_ERR_FILE" 2>/dev/null || true
  : > "$ROUND_ERR_MATRIX_FILE" 2>/dev/null || true
  # 2026-12-31 修: 实参可能是**未展开的 glob 字面量**（workflow 的 `_sync_*.log`
  #   在 cwd 里没有匹配时，bash 原样传入）。旧代码直接 cat 该字面量（2>/dev/null
  #   吞掉错误）→ 得到空 _cat → 打印「本轮无匹配错误」把整轮 500/409 全部掩盖
  #   （run 52839650584 实证: 日志里 20+ 条 unchunked 500，报告却写「无匹配错误」）。
  # 现在只接受真实存在的文件；一个都没有时明确说「无日志输入」。
  local -a _rrr_logs=()
  local _rrr_f
  for _rrr_f in "$@"; do
    [ -f "$_rrr_f" ] && _rrr_logs+=("$_rrr_f")
  done
  if [ "${#_rrr_logs[@]}" -eq 0 ]; then
    echo "每轮报告: 无可读日志输入（参数=${*:-无}），错误分布跳过——不代表本轮无错误"
    return 0
  fi
  # 顺序敏感: unchunked 要在 500 之前判，否则会被归到 5xx
  local _pat='unchunked simple update failed|object not found|rsp_code[ =:]*1001|HTTP 409|409 Conflict|HTTP 403|403 Forbidden|HTTP 5[0-9][0-9]|code:130004|context deadline exceeded|broken pipe'
  local _f _dest _bk _cat _t _c _tmpall
  _tmpall=$(mktemp)
  for _f in "${_rrr_logs[@]}"; do
    # 后端归属: 每个任务日志是 per-task 的（sync_engine 的 LOG_FILENAME），
    #   文件内第一条「开始同步: src -> dest」的 dest 根即该文件的后端
    _dest=$(grep -m1 -oE '开始同步: [^ ]+ -> [^ ]+' "$_f" 2>/dev/null | sed -E 's/.*-> //')
    if [ -n "$_dest" ]; then
      _bk=$(_round_backend_root "$_dest")
    else
      # 2026-12-31: 「开始同步」那行只 echo 到 stdout、不进 _sync_*.log ⇒ 永远 unknown。
      #   退路: ① 日志正文里的 openlist:<mount> ②「目标目录预热: /<mount>/...」。
      _bk=$(grep -m1 -oE 'openlist:[A-Za-z0-9_]+' "$_f" 2>/dev/null | head -1)
      if [ -z "$_bk" ]; then
        _bk=$(grep -m1 -oE '目标目录预热: /[A-Za-z0-9_]+' "$_f" 2>/dev/null \
          | sed -E 's|.*/|openlist:|' | head -1)
      fi
      [ -n "$_bk" ] || _bk="unknown"
    fi
    _cat=$(grep -oE "$_pat" "$_f" 2>/dev/null \
      | sed -e 's/.*unchunked.*/500 unchunked/' \
            -e 's/.*object not found.*/object not found/' \
            -e 's/.*1001.*/rsp_code 1001/' \
            -e 's/.*409.*/409/' \
            -e 's/.*403.*/403/' \
            -e 's/.*HTTP 5[0-9][0-9].*/5xx/' \
            -e 's/.*130004.*/130004/' \
            -e 's/.*deadline.*/timeout/' \
            -e 's/.*broken pipe.*/broken pipe/' \
      | sort | uniq -c)
    [ -n "$_cat" ] || continue
    while read -r _c _t; do
      [ -n "${_t:-}" ] || continue
      printf '%s\t%s\t%s\n' "$_bk" "$_t" "$_c" >> "$ROUND_ERR_MATRIX_FILE" 2>/dev/null || true
      printf '%s\t%s\n' "$_t" "$_c" >> "$_tmpall"
    done <<< "$_cat"
  done
  if [ ! -s "$_tmpall" ]; then
    rm -f "$_tmpall"
    echo "每轮报告: 本轮无匹配错误"
    return 0
  fi
  awk -F'\t' '{s[$1]+=$2} END{for(k in s) printf "%s\t%d\n", k, s[k]}' "$_tmpall" \
    | sort -t$'\t' -k2,2nr > "$ROUND_ERR_FILE"
  rm -f "$_tmpall"
  # 同一 (后端,类型) 可能来自多个日志文件 ⇒ 先合并再排序（旧版直接 sort 会留重复行）
  local _mm
  _mm=$(mktemp)
  if awk -F'\t' '{k=$1 FS $2; s[k]+=$3} END{for (k in s) {split(k,a,FS); printf "%s\t%s\t%d\n", a[1], a[2], s[k]}}' \
      "$ROUND_ERR_MATRIX_FILE" > "$_mm" 2>/dev/null; then
    mv "$_mm" "$ROUND_ERR_MATRIX_FILE" 2>/dev/null || rm -f "$_mm"
  else
    rm -f "$_mm"
  fi
  sort -t$'\t' -k3,3nr -k1,1 "$ROUND_ERR_MATRIX_FILE" -o "$ROUND_ERR_MATRIX_FILE" 2>/dev/null || true
  echo "每轮报告: 错误类型 $(wc -l < "$ROUND_ERR_FILE") 类（后端×类型 $(wc -l < "$ROUND_ERR_MATRIX_FILE") 格）"
}

# ---------- 段三：汇总 5 项（收尾调用）----------
# 数据来源: 段一落盘（②⑤）、marker 目录（①）、熔断文件（③）、段二（④）。
# 远端读取全部只读（rclone copy / cat），不触碰源端。
round_report_collect() {
  : > "$ROUND_REPORT_LOG" 2>/dev/null || true
  local _mk="/tmp/ol_round_markers"

  # ① marker 写入：按后端根聚合
  rm -rf "$_mk"; mkdir -p "$_mk" 2>/dev/null || true
  rclone copy "${SYNC_STATE_DIR:-dropbox:self-hosted/openlist/sync_state}" "$_mk" --include '*.json' \
    --exclude 'backend_dead*' --exclude 'trend.jsonl' --transfers 8 2>/dev/null || true
  {
    echo "== ① 各后端 marker 写入 =="
    if ls "$_mk"/*.json >/dev/null 2>&1; then
      python3 - "$_mk" <<'PY' 2>/dev/null || echo "  (marker 解析失败)"
import glob,json,os,sys,time
d=sys.argv[1]; now=time.time()
agg={}
for p in glob.glob(os.path.join(d,'*.json')):
    try: j=json.load(open(p))
    except Exception: continue
    dp=j.get('dest_path') or ''
    if not dp: continue
    root=dp.split('/')[0]
    a=agg.setdefault(root,{'n':0,'succ':0,'age':1e9,'ref':0})
    a['n']+=1
    if j.get('last_success'): a['succ']+=1
    if j.get('last_refusal'): a['ref']+=1
    age=(now-os.path.getmtime(p))/60
    if age<a['age']: a['age']=age
for k in sorted(agg):
    a=agg[k]
    print(f"  {k}: marker={a['n']} 带last_success={a['succ']} 带last_refusal={a['ref']} 最新={a['age']:.0f}分钟前")
PY
    else
      echo "  (无 marker 副本)"
    fi

    # ② 缺口 + ⑤ 目标端现有（段一落盘）
    echo "== ②⑤ 缺口与目标端现有（预览口径）=="
    if [ -s "$ROUND_GAP_FILE" ]; then
      awk -F'\t' '{printf "  %s: 待传=%d B / %d 文件 · 目标端现有=%d B / %d 文件\n", $1,$2,$3,$4,$5}' "$ROUND_GAP_FILE"
    else
      # 回退: 主同步 skip_preview=true 时本地无预览，读独立 openlist-preview 的产出。
      # 与 trend_capture_remaining 同一口径（那边已先行回退），保证通知与趋势一致。
      _rr_fb=$(rclone cat dropbox:self-hosted/openlist/preview_remaining.json 2>/dev/null || true)
      if [ -n "$_rr_fb" ]; then
        # 2026-12-31 修: 旧写法把 \" 塞进 f-string 表达式里（Python 不允许反斜杠转义），
        #   整段 SyntaxError 被 2>/dev/null 吞掉 → 永远「(独立 preview 结果解析失败)」。
        #   改用 % 格式化 + 纯单引号 python 程序（shell 单引号内不再出现单引号）。
        printf '%s' "$_rr_fb" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    d = {}
ps = d.get("pairs") or []
if not ps:
    print("  (独立 preview 结果为空)")
for p in ps:
    print("  %s: 待传=%s B / %s 文件 · 目标端现有=%s B / %s 文件" % (
        p.get("backend", "?"), p.get("pending_bytes", 0), p.get("pending_files", 0),
        p.get("dest_bytes", 0), p.get("dest_files", 0)))
print("  (来源: 独立 preview · %s)" % d.get("ts", "未知"))' 2>/dev/null || echo "  (独立 preview 结果解析失败)"
      else
        echo "  (无预览数据: 本地未跑预览且独立 preview 未产出)"
      fi
    fi

    # ③ 熔断
    echo "== ③ 熔断与弱证据 =="
    local _bd _bw
    _bd=$(rclone cat "${SYNC_STATE_DIR:-dropbox:self-hosted/openlist/sync_state}/backend_dead.json" 2>/dev/null || true)
    _bw=$(rclone cat "${SYNC_STATE_DIR:-dropbox:self-hosted/openlist/sync_state}/backend_dead_weak.json" 2>/dev/null || true)
    if [ -n "$_bd" ] && [ "$_bd" != "{}" ]; then
      # TTL 口径必须与 task_engine 一致（dead_at + OPENLIST_BACKEND_DEAD_TTL >= now
      # 才真的跳过该后端）。否则会出现「熔断中 剩余 0 分钟」这种误导 —— 记录在文件里
      # 但本轮根本不生效，读的人会以为该后端被跳过了。
      printf '%s' "$_bd" | TTL="${OPENLIST_BACKEND_DEAD_TTL:-1800}" python3 -c 'import json,sys,time,os
try: d=json.load(sys.stdin)
except Exception: d={}
now=int(time.time()); ttl=int(os.environ.get("TTL") or 1800)
for k,v in d.items():
    da=int(v.get("dead_at",0) or 0)
    left=da+ttl-now
    if left>0: print(f"  {k}: 熔断中 剩余 {left//60} 分钟")
    else: print(f"  {k}: 记录已过期（TTL 已过，本轮不跳过；下轮成功后自动清理）")' 2>/dev/null || echo "  (熔断文件解析失败)"
    else
      echo "  无后端处于熔断"
    fi
    if [ -n "$_bw" ] && [ "$_bw" != "{}" ]; then
      printf '%s' "$_bw" | python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: d={}
for k,v in d.items():
    print(f"  {k}: 弱证据 streak={v.get(\"streak\",0)}")' 2>/dev/null || true
    fi

    # ④ 错误类型
    echo "== ④ 错误类型分布 =="
    if [ -s "$ROUND_ERR_FILE" ]; then
      awk -F'\t' '{printf "  %s: %s\n", $1, $2}' "$ROUND_ERR_FILE"
      # 新目标(2026-12-31): 「后端 × 类型」矩阵（后端归属见 round_report_classify_errors）
      if [ -s "$ROUND_ERR_MATRIX_FILE" ]; then
        echo "  — 按后端 —"
        awk -F'\t' '{printf "  %s | %s: %s\n", $1, $2, $3}' "$ROUND_ERR_MATRIX_FILE" | head -40
      fi
    else
      echo "  本轮无匹配错误"
    fi
  } >> "$ROUND_REPORT_LOG" 2>&1
  echo "每轮报告已生成: $ROUND_REPORT_LOG"

  # ===== 新目标(2026-12-31): 报告落 Dropbox（round_report.json）=====
  # 只在 job 日志里 = 每次要看都得翻 2 万行；落 Dropbox 后随时 rclone cat 可得。
  # 失败不阻断（报告是旁路）。
  local _rr_json="/tmp/ol_round_report.json"
  python3 - "$ROUND_REPORT_LOG" "$ROUND_ERR_FILE" "$ROUND_ERR_MATRIX_FILE" "$ROUND_GAP_FILE" \
      "$_rr_json" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${GITHUB_RUN_ID:-}" <<'PY' 2>/dev/null || true
import json, sys
text_f, err_f, mat_f, gap_f, out, ts, run_id = sys.argv[1:8]
d = {"ts": ts, "run_id": run_id}
try:
    d["report_text"] = open(text_f, encoding="utf-8", errors="ignore").read()
except Exception:
    d["report_text"] = ""
errs = {}
try:
    for line in open(err_f, encoding="utf-8", errors="ignore"):
        p = line.rstrip("\n").split("\t")
        if len(p) == 2 and p[1].strip().isdigit():
            errs[p[0]] = int(p[1])
except Exception:
    pass
d["errors"] = errs
mat = []
try:
    for line in open(mat_f, encoding="utf-8", errors="ignore"):
        p = line.rstrip("\n").split("\t")
        if len(p) == 3 and p[2].strip().isdigit():
            mat.append({"backend": p[0], "type": p[1], "count": int(p[2])})
except Exception:
    pass
d["error_matrix"] = mat
backs = []
try:
    for line in open(gap_f, encoding="utf-8", errors="ignore"):
        p = line.rstrip("\n").split("\t")
        if len(p) >= 5:
            def n(x):
                return int(x) if x.strip().isdigit() else x.strip()
            backs.append({"backend": p[0], "pending_bytes": n(p[1]), "pending_files": n(p[2]),
                          "dest_bytes": n(p[3]), "dest_files": n(p[4])})
except Exception:
    pass
d["backends"] = backs
open(out, "w", encoding="utf-8").write(json.dumps(d, ensure_ascii=False, indent=1))
PY
  if [ -s "$_rr_json" ]; then
    timeout 60 rclone copyto "$_rr_json" dropbox:self-hosted/openlist/round_report.json >/dev/null 2>&1 \
      && echo "每轮报告已落盘: dropbox:self-hosted/openlist/round_report.json" \
      || echo "⚠️ 每轮报告落 Dropbox 失败（不阻断）"
  fi
}

# 把 5 项压成 Telegram 分节（供 sync_trend.sh 调用）。
# 版式遵守规范: 分节用 tg_add_section、kv 用 tg_add_kv、条目用 tg_add_entry。
round_report_add_to_msg() {
  local _var="$1"
  [ -s "$ROUND_REPORT_LOG" ] || return 0
  tg_add_section "$_var" "📋 必报 5 项"
  # 每条已带 "  " 前缀，转成树形条目；过长截断避免刷屏
  local _n=0 _line
  while IFS= read -r _line; do
    case "$_line" in
      "== "*) tg_add_entry "$_var" "${_line#== }"; continue ;;
    esac
    _n=$((_n + 1))
    [ "$_n" -gt 12 ] && { tg_add_entry "$_var" "还有更多，见日志"; break; }
    tg_add_entry "$_var" "${_line#  }"
  done < "$ROUND_REPORT_LOG"
}
