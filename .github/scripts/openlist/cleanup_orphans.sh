#!/bin/bash
# ===== OpenList — 目标端短哈希孤儿清理（2026-12-04）=====
# 背景: wopan176Crypt / wopan175（及另两个 openlist 目标）堆积大量「短哈希形态」文件:
#   a) 文件名 ^[0-9a-f]{8}\.[A-Za-z0-9]{1,8}$（方法2·短名直传落点）
#   b) 顶层目录 ^[0-9a-f]{8}$ 下的文件（目录级折叠落点 <root>/<hash8>/<file>）
#   sync_engine.sh 的镜像清理对这两种形态硬保护；sync_marker.sh 的已对齐收尾删除
#   默认关闭 ⇒ 原名落位后只剔 marker 记录、不删远端文件 ⇒ 无记录孤儿，永不清理。
#
# 删除判据（三条同时满足，缺一不删）:
#   ① 短哈希形态；② 未被本对任何 marker 的 fixed_files[].alternative 引用；
#   ③ 源端没有同相对路径的文件（源端列举失败 ⇒ 整对跳过，宁漏勿错）。
#
# 用法: cleanup_orphans.sh <src_root> <dst_root> <markers_dir> <scan|delete> [out_json]
#   例: cleanup_orphans.sh onedrive:1 openlist:wopan176Crypt/1 /tmp/sync_state delete /tmp/l.json
set -u
SRC="${1:-}"; DST="${2:-}"; MD="${3:-}"; MODE="${4:-scan}"; OUT="${5:-}"
if [ -z "$SRC" ] || [ -z "$DST" ] || [ -z "$MD" ]; then
  echo "用法: cleanup_orphans.sh <src_root> <dst_root> <markers_dir> <scan|delete> [out_json]" >&2
  exit 2
fi
[ -d "$MD" ] || { echo "markers_dir 不存在: $MD" >&2; exit 2; }
[ "$MODE" = "delete" ] || [ "$MODE" = "scan" ] || { echo "mode 只能是 scan/delete" >&2; exit 2; }
case "$DST" in openlist:*) : ;; *) echo "⛔ 只允许清理 openlist: 目标端: $DST" >&2; exit 2 ;; esac

WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
echo "== 列举源端（只读）: $SRC =="
rclone lsjson "$SRC" --recursive --files-only --no-mimetype --no-modtime > "$WORK/src.json" 2>"$WORK/src.err" \
  && python3 -c "import json,sys; d=json.load(open('$WORK/src.json')); sys.exit(0 if isinstance(d,list) else 1)" \
  || { echo "⛔ 源端列举失败，整对跳过（宁漏勿错）: $(head -1 "$WORK/src.err")" >&2; exit 3; }
echo "== 列举目标端: $DST =="
rclone lsjson "$DST" --recursive --files-only --no-mimetype --no-modtime > "$WORK/dst.json" 2>"$WORK/dst.err" \
  || { echo "⛔ 目标端列举失败，整对跳过: $(head -1 "$WORK/dst.err")" >&2; exit 4; }
echo "== 提取 marker 引用 =="
python3 - "$MD" "$DST" > "$WORK/refs.txt" <<'PY'
import json, os, sys
md, root = sys.argv[1], sys.argv[2].rstrip("/")
out = set()
for fn in sorted(os.listdir(md)):
    if not fn.endswith(".json"):
        continue
    try:
        j = json.load(open(os.path.join(md, fn), encoding="utf-8"))
    except Exception:
        continue
    if (j.get("dest_path") or "").rstrip("/") != root:
        continue
    for f in (j.get("fixed_files") or []):
        alt = (f.get("alternative") or "").strip()
        if not alt or alt == "null":
            continue
        while alt.startswith("./"):
            alt = alt[2:]
        while "//" in alt:
            alt = alt.replace("//", "/")
        out.add(alt)
for p in sorted(out):
    print(p)
PY
python3 - "$WORK/src.json" "$WORK/dst.json" "$WORK/refs.txt" "$DST" "$MODE" "$OUT" "$WORK/cand.txt" <<'PY'
import json, os, re, sys
src_p, dst_p, ref_p, dst_root, mode, out_json, cand_p = sys.argv[1:8]
src = json.load(open(src_p, encoding="utf-8")) or []
dst = json.load(open(dst_p, encoding="utf-8")) or []
refs = set(l.strip() for l in open(ref_p, encoding="utf-8") if l.strip())
src_set = set(f.get("Path") or "" for f in src)
hash_name = re.compile(r"^[0-9a-f]{8}\.[A-Za-z0-9]{1,8}$")
hash_dir = re.compile(r"^[0-9a-f]{8}$")
def is_shorthash(p):
    parts = p.split("/")
    if hash_name.match(parts[-1]):
        return True
    return len(parts) > 1 and bool(hash_dir.match(parts[0])) and parts[0] != parts[-1]
short = [f for f in dst if is_shorthash(f.get("Path") or "")]
include_plain = os.environ.get('INCLUDE_PLAIN', '0') in ('1', 'true', 'yes')
if include_plain and len(src) == 0:
    raise SystemExit('INCLUDE_PLAIN=1 but source listing is empty; refuse')
pool = dst if include_plain else short
cand = [f for f in pool if (f.get("Path") or "") not in refs and (f.get("Path") or "") not in src_set]
with open(cand_p, "w", encoding="utf-8") as fh:
    for f in cand:
        fh.write(f.get("Path") or ""); fh.write("\n")
res = {"dst_root": dst_root, "mode": mode,
       "src_files": len(src), "dst_files": len(dst),
       "short_hash_files": len(short), "short_hash_bytes": sum(int(f.get("Size") or 0) for f in short),
       "protected_by_marker": len([f for f in short if (f.get("Path") or "") in refs]),
       "protected_by_source": len([f for f in short if (f.get("Path") or "") not in refs and (f.get("Path") or "") in src_set]),
       "candidates": len(cand), "candidate_bytes": sum(int(f.get("Size") or 0) for f in cand),
       "deleted": 0, "delete_failed": 0}
if out_json:
    json.dump(res, open(out_json, "w"), ensure_ascii=False, indent=1)
print(json.dumps(res, ensure_ascii=False))
PY
# 候选生成失败（如 INCLUDE_PLAIN=1 但源端为空）时 python 非零退出且不产出 cand.txt，
# 这里必须兜住；否则脚本会带着空候选继续跑并 exit 0，把拒绝逻辑吞掉。
[ -f "$WORK/cand.txt" ] || { echo "⛔ 候选生成失败，中止（不删除任何文件）" >&2; exit 5; }

if [ "$MODE" = "delete" ]; then
  TOTAL=$(wc -l < "$WORK/cand.txt")
  echo "== 删除候选: $TOTAL 个（批量 --files-from，无上限）=="
  OK=0; FAIL=0
  # 批量删除: 逐文件 deletefile 每个约 2-4s（2000 个要 1-2 小时），改用
  #   `rclone delete --files-from`（内部并发）。失败再逐文件兜底重试一次。
  if [ "$TOTAL" -gt 0 ]; then
    if rclone delete "$DST" --files-from "$WORK/cand.txt"          --transfers "${OPENLIST_CLEANUP_TRANSFERS:-8}" --checkers 8          --retries 2 --low-level-retries 3 >/dev/null 2>&1; then
      OK="$TOTAL"
    else
      echo "  ⚠️ 批量删除返回非零，转为逐文件兜底（仍失败才计失败）"
      while IFS= read -r p; do
        [ -n "$p" ] || continue
        if rclone deletefile "$DST/$p" >/dev/null 2>&1; then
          OK=$((OK+1))
        else
          FAIL=$((FAIL+1))
          echo "  ⚠️ 删除失败: $DST/$p"
        fi
      done < "$WORK/cand.txt"
    fi
  fi
  echo "== 删除完成: 成功 $OK · 失败 $FAIL =="
    # 安全闸: 候选占比过高（>30% 目标端文件）多半是「列举不全」而不是真孤儿，
  # 默认拒绝删除，需人工看台账后用 OPENLIST_CLEANUP_MAX_RATIO=1.0 放行。
  _max_ratio="${OPENLIST_CLEANUP_MAX_RATIO:-0.30}"
  _dst_n=$(python3 -c "import json,sys;print(len(json.load(open('$WORK/dst.json'))))" 2>/dev/null || echo 0)
  if [ "${_dst_n:-0}" -gt 0 ] && [ "$TOTAL" -gt 0 ]; then
    _too_many=$(python3 -c "print(1 if $TOTAL/$_dst_n > $_max_ratio else 0)" 2>/dev/null || echo 0)
    if [ "$_too_many" = "1" ]; then
      echo "⛔ 候选 $TOTAL / 目标端 $_dst_n 超过比例闸 $_max_ratio —— 疑似列举不全，跳过删除（可用 OPENLIST_CLEANUP_MAX_RATIO=1.0 放行）"
      TOTAL=0
    fi
  fi
if [ -n "$OUT" ] && [ -f "$OUT" ]; then
    python3 - "$OUT" "$OK" "$FAIL" <<'PY'
import json, sys
p, ok, fail = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
j = json.load(open(p, encoding="utf-8"))
j["deleted"] = ok; j["delete_failed"] = fail
json.dump(j, open(p, "w"), ensure_ascii=False, indent=1)
PY
  fi
else
  echo "== 扫描模式：未删除任何文件 =="
fi