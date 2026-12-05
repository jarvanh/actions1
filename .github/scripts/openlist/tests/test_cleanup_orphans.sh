#!/bin/bash
# cleanup_orphans.sh 回归测试（2026-12-04）
# 锁死删除判据: ①短哈希形态 ②未被 marker 引用 ③源端无同名 ⇒ 才删。
# 另锁死: 源端列举失败必须整对跳过（宁漏勿错）。
set -u
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
_REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
SCRIPT="$_REPO_ROOT/.github/scripts/openlist/cleanup_orphans.sh"
WORK=$(mktemp -d); MD="$WORK/markers"; BIN="$WORK/bin"; mkdir -p "$MD" "$BIN"
cat > "$MD/m.json" <<'JSON'
{"dest_path":"openlist:wopanX/1","fixed_files":[{"original":"a.mp4","alternative":"deadbeef/a.mp4"}]}
JSON
cat > "$WORK/dst.json" <<'JSON'
[{"Path":"abc12345.mp4","Size":100},
 {"Path":"deadbeef/a.mp4","Size":200},
 {"Path":"keep/real.mp4","Size":300}]
JSON
cat > "$WORK/src.json" <<'JSON'
[{"Path":"keep/real.mp4","Size":300},
 {"Path":"11112222.mp4","Size":50}]
JSON
CALLS="$WORK/calls.log"; : > "$CALLS"
cat > "$BIN/rclone" <<STUB
#!/bin/bash
echo "\$*" >> "$CALLS"
case "\$1" in
  lsjson) case "\$2" in
            onedrive:*) cat "$WORK/src.json" ;;
            openlist:*) cat "$WORK/dst.json" ;;
            *) echo "[]" ;;
          esac ;;
  deletefile) exit 0 ;;
  *) exit 0 ;;
esac
STUB
chmod +x "$BIN/rclone"
# 场景1: delete 模式
OUT="$WORK/out.json"
PATH="$BIN:$PATH" bash "$SCRIPT" "onedrive:1" "openlist:wopanX/1" "$MD" delete "$OUT" > "$WORK/o1.txt" 2>&1; rc=$?
[ "$rc" -eq 0 ] && ok "1 退出码 0" || bad "1 rc=$rc: $(tail -2 "$WORK/o1.txt")"
[ "$(jq -r .candidates "$OUT")" = "1" ] && ok "2 候选 1 个（marker 引用/源端已有的都排除）" || bad "2 $(jq -c . "$OUT")"
[ "$(jq -r .deleted "$OUT")" = "1" ] && ok "3 删除 1 个" || bad "3 $(jq -c .deleted "$OUT")"
grep -qE "delete openlist:wopanX/1 --files-from" "$CALLS" && ok "4 走批量 delete --files-from（路径在候选清单里）" || bad "4 $(grep -E "delete|deletefile" "$CALLS" | head -3)"
grep -q "deadbeef/a.mp4" "$CALLS" && bad "5 marker 引用的被误删" || ok "5 marker 引用的未删"
grep -q "keep/real.mp4" "$CALLS" && bad "6 源端存在的被误删" || ok "6 源端存在的未删"
# 场景2: scan 模式不删
: > "$CALLS"
PATH="$BIN:$PATH" bash "$SCRIPT" "onedrive:1" "openlist:wopanX/1" "$MD" scan > /dev/null 2>&1
[ -s "$CALLS" ] && grep -q deletefile "$CALLS" && bad "7 scan 模式发生删除" || ok "7 scan 模式零删除"
# 场景3: 源端列举失败 → 整对跳过
cat > "$WORK/bad_src.sh" <<STUB2
#!/bin/bash
exit 1
STUB2
chmod +x "$WORK/bad_src.sh"
cat > "$BIN/rclone" <<STUB3
#!/bin/bash
case "\$1" in
  lsjson) case "\$2" in onedrive:*) echo "boom" >&2; exit 1 ;; *) cat "$WORK/dst.json" ;; esac ;;
  deletefile) echo "deletefile \$*" >> "$CALLS"; exit 0 ;;
  *) exit 0 ;;
esac
STUB3
chmod +x "$BIN/rclone"
: > "$CALLS"
PATH="$BIN:$PATH" bash "$SCRIPT" "onedrive:1" "openlist:wopanX/1" "$MD" delete "$WORK/o3.json" > "$WORK/o3.txt" 2>&1; rc=$?
[ "$rc" -ne 0 ] && ok "8 源端列举失败时非零退出" || bad "8 rc=$rc"
grep -q deletefile "$CALLS" && bad "9 源端列举失败仍删除" || ok "9 源端列举失败不删除"

# 场景4: INCLUDE_PLAIN=1 普通孤儿也进候选
cat > "$WORK/dst2.json" <<'JSON'
[{"Path":"abc12345.mp4","Size":100},{"Path":"plain/leftover.mkv","Size":500},{"Path":"keep/real.mp4","Size":300}]
JSON
cat > "$BIN/rclone" <<STUB4
#!/bin/bash
case "\$1" in
  lsjson) case "\$2" in onedrive:*) cat "$WORK/src.json" ;; openlist:*) cat "$WORK/dst2.json" ;; esac ;;
  deletefile) echo "deletefile \$*" >> "\$CALLS" ;;
esac
STUB4
chmod +x "$BIN/rclone"
CALLS="$WORK/calls2.log"; : > "$CALLS"
OUT2="$WORK/out2.json"
INCLUDE_PLAIN=1 PATH="$BIN:$PATH" bash "$SCRIPT" "onedrive:1" "openlist:wopanX/1" "$MD" scan "$OUT2" > "$WORK/o4.txt" 2>&1; rc=$?
[ "$rc" -eq 0 ] && ok "10 INCLUDE_PLAIN 扫描成功" || bad "10 rc=$rc: $(tail -2 "$WORK/o4.txt")"
[ "$(jq -r .candidates "$OUT2")" = "2" ] && ok "11 候选含短哈希+普通孤儿共 2 个" || bad "11 $(jq -c .candidates "$OUT2")，内容 $(jq -c . "$OUT2" 2>/dev/null | head -c 200)"

# 场景5: INCLUDE_PLAIN=1 且源端为空 → 拒绝
cat > "$WORK/src_empty.json" <<'JSON'
[]
JSON
cat > "$BIN/rclone" <<STUB5
#!/bin/bash
case "\$1" in
  lsjson) case "\$2" in onedrive:*) cat "$WORK/src_empty.json" ;; openlist:*) cat "$WORK/dst2.json" ;; esac ;;
esac
STUB5
chmod +x "$BIN/rclone"
INCLUDE_PLAIN=1 PATH="$BIN:$PATH" bash "$SCRIPT" "onedrive:1" "openlist:wopanX/1" "$MD" scan "$WORK/out5.json" > "$WORK/o5.txt" 2>&1; rc=$?
[ "$rc" -ne 0 ] && ok "12 源端为空时拒绝（防空源误删）" || bad "12 rc=$rc"
rm -rf "$WORK"
echo "TOTAL PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
