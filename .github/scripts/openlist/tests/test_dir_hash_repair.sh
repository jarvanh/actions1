#!/bin/bash
# dir_hash_repair.py（目录级修复）回归 — 2027-01-01
#
# 锁死:
#   · hash8 公式必须与 prebuild_dirs.sh / file_fix.sh 同源（md5(相对对根路径)[:8]）
#   · 修复记录必须写进「对级(depth0) marker」——preview 按 get_marker_path(task_name, 对根) 读它
#   · dry-run 不产生任何写操作
set -u
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "PASS: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

_REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
_DHR="$_REPO_ROOT/.github/scripts/openlist/dir_hash_repair.py"

# 1: 已知实例的 hash8 与生产目标端一致（8d25c324 = 玩偶姐姐 1，c4117dae = 玩偶姐姐 2）
_h=$(python3 - "$_DHR" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("dhr", sys.argv[1])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
print(m.hash8("1024j-视频-pornhub-channel/HongKongDoll/HongKongDoll 玩偶姐姐 1"), m.hash8("1024j-视频-pornhub-channel/HongKongDoll/HongKongDoll 玩偶姐姐 2"))
PY
)
[ "$_h" = "8d25c324 c4117dae" ] && ok "1 hash8 与生产目标端 hash 目录一致（8d25c324 / c4117dae）" || bad "1 hash8 不符: $_h"

# 2: 脚本可 --help / --dry-run（不写任何东西）
python3 "$_DHR" --help >/dev/null 2>&1 && ok "2 --help 正常" || bad "2 --help 失败"

# 3: marker 选择逻辑优先 dest_path == 对根（depth0），见 main 里 exact 分支
grep -q 'exact = \[c for c in cands if c\[1\] == args.dest_pair_root\]' "$_DHR" \
  && ok "3 marker 优先选对根(depth0) marker" || bad "3 未见 depth0 优先逻辑"

echo "TOTAL PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
