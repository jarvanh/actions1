#!/bin/bash
# ===== OpenList — 短哈希残留只读清点（2026-12-04）=====
# 背景: wopan176Crypt / wopan175 目标端堆积大量「短哈希形态」文件:
#   a) 文件名 ^[0-9a-f]{8}\.[A-Za-z0-9]{1,8}$（方法2·短名直传落点）
#   b) 顶层目录 ^[0-9a-f]{8}$ 下的文件（目录级折叠落点 <root>/<hash8>/<file>）
#   sync_engine.sh 的镜像清理对这两种形态**硬保护**（n_protected++），
#   sync_marker.sh 的「已对齐收尾删除」默认关闭（OPENLIST_CARRY_DELETE_ALIGNED=0）
#   ⇒ 原名落位后只剔 marker 记录、不删远端文件，成为「无记录孤儿」，永不清理。
#
# 本脚本**只读**：在**单个同步对根**（dest_path）下，把短哈希形态文件与
#   「该对 marker 引用的替代路径」求差，输出孤儿候选数量/字节/Top20。
#   按对根（而非后端根）扫描，与镜像清理的保护口径一致。不删除任何文件。
#
# 用法: scan_orphans.sh <pair_root> <markers_dir> [out_json]
#   例: scan_orphans.sh openlist:wopan176Crypt/1 /tmp/sync_state /tmp/scan.json
set -u
PAIR_ROOT="${1:-}"; MARKERS_DIR="${2:-}"; OUT_JSON="${3:-}"
if [ -z "$PAIR_ROOT" ] || [ -z "$MARKERS_DIR" ]; then
  echo "用法: scan_orphans.sh <pair_root> <markers_dir> [out_json]" >&2; exit 1
fi
[ -d "$MARKERS_DIR" ] || { echo "markers_dir 不存在: $MARKERS_DIR" >&2; exit 1; }
TARGET_JSON=$(mktemp); REF_TXT=$(mktemp)
trap 'rm -f "$TARGET_JSON" "$REF_TXT"' EXIT
echo "== 列举目标端: $PAIR_ROOT =="
rclone lsjson "$PAIR_ROOT" --recursive --files-only --no-mimetype --no-modtime > "$TARGET_JSON" 2>/dev/null || { echo "❌ 目标端列举失败: $PAIR_ROOT" >&2; exit 1; }
echo "== 提取 marker 引用（dest_path 精确等于 $PAIR_ROOT）=="
python3 - "$MARKERS_DIR" "$PAIR_ROOT" > "$REF_TXT" <<'PY'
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
python3 - "$TARGET_JSON" "$REF_TXT" "$PAIR_ROOT" "$OUT_JSON" <<'PY'
import json, re, sys
target, ref, root, out_json = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
files = json.load(open(target, encoding="utf-8"))
refs = set(l.strip() for l in open(ref, encoding="utf-8") if l.strip())
hash_name = re.compile(r"^[0-9a-f]{8}\.[A-Za-z0-9]{1,8}$")
hash_dir = re.compile(r"^[0-9a-f]{8}$")
def is_shorthash(p):
    parts = p.split("/")
    if hash_name.match(parts[-1]):
        return True
    return len(parts) > 1 and bool(hash_dir.match(parts[0])) and parts[0] != parts[-1]
total = len(files)
total_b = sum(int(f.get("Size") or 0) for f in files)
short = [f for f in files if is_shorthash(f.get("Path") or "")]
short_b = sum(int(f.get("Size") or 0) for f in short)
orph = [{"path": f.get("Path") or "", "size": int(f.get("Size") or 0)}
        for f in short if (f.get("Path") or "") not in refs]
orph_b = sum(x["size"] for x in orph)
orph.sort(key=lambda x: -x["size"])
res = {"pair_root": root, "files_total": total, "bytes_total": total_b,
       "marker_refs": len(refs), "short_hash_files": len(short), "short_hash_bytes": short_b,
       "orphan_files": len(orph), "orphan_bytes": orph_b, "top20": orph[:20]}
if out_json:
    json.dump(res, open(out_json, "w"), ensure_ascii=False, indent=1)
print(json.dumps({k: v for k, v in res.items() if k != "top20"}, ensure_ascii=False))
print("Top20 孤儿（按字节降序）:")
for x in res["top20"]:
    print("  %12d  %s" % (x["size"], x["path"][:100]))
PY
echo "✅ 清点完成（只读，未删除任何文件）"