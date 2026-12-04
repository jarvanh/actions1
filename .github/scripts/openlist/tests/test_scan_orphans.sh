#!/bin/bash
# scan_orphans.sh 回归测试（2026-12-04）
# 锁死: ①短哈希文件名/哈希目录两种形态被识别 ②marker 引用的不算孤儿
#       ③普通文件不参与 ④只读（不出现删除类调用）
set -u
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
_REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
SCRIPT="$_REPO_ROOT/.github/scripts/openlist/scan_orphans.sh"
WORK=$(mktemp -d); MD="$WORK/markers"; BIN="$WORK/bin"; mkdir -p "$MD" "$BIN"
cat > "$WORK/target.json" <<'JSON'
[
 {"Path":"abc12345.mp4","Size":100},
 {"Path":"deadbeef/a.mp4","Size":200},
 {"Path":"normal/file.mp4","Size":300},
 {"Path":"normal/zz.mp4","Size":400}
]
JSON
cat > "$MD/t1.json" <<'JSON'
{"dest_path":"openlist:wopanX/1","fixed_files":[{"original":"a.mp4","alternative":"deadbeef/a.mp4"}]}
JSON
# PATH 桩: 只实现 lsjson，并记录所有调用（出现 delete/purge 即判失败）
CALLS="$WORK/calls.log"; : > "$CALLS"
cat > "$BIN/rclone" <<STUB
#!/bin/bash
echo "\$*" >> "$CALLS"
case "\$1" in
  lsjson) cat "$WORK/target.json" ;;
  *) echo "UNEXPECTED rclone call: \$*" >&2; exit 1 ;;
esac
STUB
chmod +x "$BIN/rclone"
OUT="$WORK/out.json"
PATH="$BIN:$PATH" bash "$SCRIPT" "openlist:wopanX/1" "$MD" "$OUT" > "$WORK/stdout.txt" 2>&1; rc=$?
[ "$rc" -eq 0 ] && ok "1 退出码 0" || bad "1 rc=$rc: $(tail -2 "$WORK/stdout.txt")"
[ -f "$OUT" ] && ok "2 输出 JSON 已生成" || bad "2 无输出"
[ "$(jq -r .files_total "$OUT" 2>/dev/null)" = "4" ] && ok "3 目标端文件总数 4" || bad "3 $(jq -c .files_total "$OUT" 2>/dev/null)"
[ "$(jq -r .short_hash_files "$OUT" 2>/dev/null)" = "2" ] && ok "4 短哈希形态识别 2 个" || bad "4 $(jq -c .short_hash_files "$OUT" 2>/dev/null)"
[ "$(jq -r .orphan_files "$OUT" 2>/dev/null)" = "1" ] && ok "5 孤儿 1 个（marker 引用的不算）" || bad "5 $(jq -c .orphan_files "$OUT" 2>/dev/null)"
[ "$(jq -r .orphan_bytes "$OUT" 2>/dev/null)" = "100" ] && ok "6 孤儿字节 100" || bad "6 $(jq -c .orphan_bytes "$OUT" 2>/dev/null)"
[ "$(jq -r '.top20[0].path' "$OUT" 2>/dev/null)" = "abc12345.mp4" ] && ok "7 Top1 = abc12345.mp4" || bad "7 $(jq -c .top20 "$OUT" 2>/dev/null)"
grep -qE "delete|purge|moveto" "$CALLS" && bad "8 出现删除类调用（应只读）" || ok "8 全程只读，无删除调用"
rm -rf "$WORK"
echo "TOTAL PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1