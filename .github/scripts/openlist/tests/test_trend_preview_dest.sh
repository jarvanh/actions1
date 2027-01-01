#!/bin/bash
# ===== 锁定: 落盘量口径（预览快照）与 landed_rate（2027-01-01 主人定）=====
#
# 背景: per-pair dest 采样（dest_mount_bytes）只在「顶层 marker 写入」轮才有；
#   大多数轮次只写子目录 marker ⇒ 采样 0 对 ⇒ dest_total_bytes=null、landed=null。
#   新口径: 预览 workflow 每轮追加 preview_dest_history.jsonl
#   {ts,dest_total_bytes,per_backend}；trend python 段读最近一条填 dest_total，
#   并和上一轮 trend 的 dest_total 求差当 landed（max(0,·)），再算 landed_rate。
#
# 锁定:
#   P1 无 mount 采样 + 有预览快照 ⇒ dest_total_source=preview，dest_total=快照值
#   P2 上一轮 trend 有 dest_total ⇒ landed = 差（max(0)），landed_rate=landed/transferred
#   P3 预览快照比上一轮小（清理/删除）⇒ landed=0（不产生负落地）
#   P4 无预览快照、无 mount 采样 ⇒ dest_total/landed/landed_rate 均 null
#   P5 有 mount 采样 ⇒ 仍用 mount 口径（source=mount）
set -u
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

_REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
TR="$_REPO_ROOT/.github/scripts/openlist/sync_trend.sh"
PV="$_REPO_ROOT/.github/workflows/openlist-preview.yml"

W="$(mktemp -d)"
trap 'rm -rf "$W"' EXIT

# 从 sync_trend.sh 抽出 trend_record_and_notify 里的 python 段（起于 <<'PYEOF'，止于 PYEOF）
_start=$(grep -n '"\$_miss_files" "\$_fix_files"' "$TR" | head -1 | cut -d: -f1)
_end=$(awk -v s="$_start" 'NR>s && $0=="PYEOF"{print NR; exit}' "$TR")
sed -n "$((_start+1)),$((_end-1))p" "$TR" > "$W/prog.py"
[ -s "$W/prog.py" ] || { echo "抽取 python 段失败"; exit 1; }

run_case() { # $1=trend-file $2=tbf $3=pdh
  python3 "$W/prog.py" "$1" "$2" "2027-01-01T02:00:00Z" r1 schedule 60 "$4" '' 1 2 16 0 "$3"
}
field() { tail -1 "$1" | python3 -c "import json,sys;d=json.load(sys.stdin);print(d.get('$2'))"; }

# P1/P2: 无 mount，有快照 + 上轮 dest_total=1000，本轮快照 1500，transferred 500
: > "$W/tb.json"
printf '%s\n' '{"ts":"2027-01-01T00:00:00Z","transferred_bytes":100,"dest_total_bytes":1000}' > "$W/t1.jsonl"
printf '%s\n' '{"ts":"2027-01-01T01:00:00Z","dest_total_bytes":1500,"per_backend":{}}' > "$W/pdh.jsonl"
run_case "$W/t1.jsonl" "$W/tb.json" "$W/pdh.jsonl" 500
[ "$(field "$W/t1.jsonl" dest_total_bytes)" = "1500" ] && ok "P1 预览快照填 dest_total=1500" || bad "P1: $(tail -1 $W/t1.jsonl)"
[ "$(field "$W/t1.jsonl" dest_total_source)" = "preview" ] && ok "P1b source=preview" || bad "P1b"
[ "$(field "$W/t1.jsonl" landed_bytes)" = "500" ] && ok "P2 landed=1500-1000=500" || bad "P2: $(field "$W/t1.jsonl" landed_bytes)"
[ "$(field "$W/t1.jsonl" landed_rate)" = "1.0" ] && ok "P2b landed_rate=500/500=1.0" || bad "P2b: $(field "$W/t1.jsonl" landed_rate)"

# P3: 快照变小（1500→1200）⇒ landed 0（不写负）
: > "$W/tb.json"
printf '%s\n' '{"ts":"2027-01-01T00:00:00Z","transferred_bytes":100,"dest_total_bytes":1500}' > "$W/t3.jsonl"
printf '%s\n' '{"ts":"2027-01-01T01:00:00Z","dest_total_bytes":1200,"per_backend":{}}' > "$W/pdh3.jsonl"
run_case "$W/t3.jsonl" "$W/tb.json" "$W/pdh3.jsonl" 500
[ "$(field "$W/t3.jsonl" landed_bytes)" = "0" ] && ok "P3 快照变小 ⇒ landed=0（max(0)）" || bad "P3: $(field "$W/t3.jsonl" landed_bytes)"

# P4: 无快照且无 mount ⇒ 全 null
: > "$W/tb.json"; : > "$W/pdh_empty.jsonl"
printf '%s\n' '{"ts":"2027-01-01T00:00:00Z","transferred_bytes":100}' > "$W/t4.jsonl"
run_case "$W/t4.jsonl" "$W/tb.json" "$W/pdh_empty.jsonl" 500
[ "$(field "$W/t4.jsonl" dest_total_bytes)" = "None" ] && ok "P4 无数据 ⇒ dest_total=null" || bad "P4: $(field "$W/t4.jsonl" dest_total_bytes)"
[ "$(field "$W/t4.jsonl" landed_rate)" = "None" ] && ok "P4b 无数据 ⇒ landed_rate=null" || bad "P4b"

# P5: mount 采样在场 ⇒ source=mount
printf '%s\n' '{"openlist:wopan175/3":1000}' > "$W/tb5.json"
printf '%s\n' '{"ts":"2027-01-01T00:00:00Z","transferred_bytes":100,"dest_mount_bytes":{"openlist:wopan175/3":800}}' > "$W/t5.jsonl"
run_case "$W/t5.jsonl" "$W/tb5.json" "$W/pdh.jsonl" 500
[ "$(field "$W/t5.jsonl" dest_total_source)" = "mount" ] && ok "P5 mount 采样优先 source=mount" || bad "P5: $(field "$W/t5.jsonl" dest_total_source)"
[ "$(field "$W/t5.jsonl" landed_bytes)" = "200" ] && ok "P5b landed=1000-800=200（mount 口径）" || bad "P5b: $(field "$W/t5.jsonl" landed_bytes)"

# P6: 预览 workflow 确实写快照文件（静态断言）
grep -q 'preview_dest_history.jsonl' "$PV" && ok "P6 preview workflow 写 preview_dest_history.jsonl" || bad "P6"

echo "----------"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
