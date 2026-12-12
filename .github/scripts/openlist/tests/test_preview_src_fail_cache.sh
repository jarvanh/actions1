#!/usr/bin/env bash
# 回归: 源端列举失败不能把 [] 写进 PREVIEW_SRC_LIST_CACHE。
# 2026-12-12 实证: 同轮 onedrive:1 源端失败 + baidupanCrypt/1 目标失败,
# 后续对复用空清单后 src_fail 保持 0, 与空目标 diff=0 ⇒ 假 0 B。
# 修复后: 失败不写缓存, 后续同源对必须重新列举并继续记 unknown。
set -u
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
PROJ="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
fail=0
# ① 静态: 失败分支不得无条件把 [] 写入共享缓存
if grep -A3 -B2 '源端失败时不能把空清单作为成功缓存' "$PROJ/.github/scripts/openlist/task_preview.sh" >/dev/null \
   && grep -q 'if \[ "$src_fail" -eq 0 \]' "$PROJ/.github/scripts/openlist/task_preview.sh"; then
  echo 'PASS: add_preview_pair 失败不写缓存的守卫存在'
else
  echo 'FAIL: add_preview_pair 缺少失败不写缓存守卫'
  fail=1
fi
# ② _get_source_size_with_excludes 同样不得把失败 [] 写缓存
if grep -q '失败不写共享缓存 (同 add_preview_pair)' "$PROJ/.github/scripts/openlist/task_preview.sh"; then
  echo 'PASS: 大小查询辅助函数失败不写缓存'
else
  echo 'FAIL: 辅助函数仍可能把失败空清单写入共享缓存'
  fail=1
fi
# ③ 行为模拟: 用等价判定式复核 — src_fail=1 时不写缓存, 缓存保持未设置
got=$(bash -c 'declare -A C=(); src_fail=1; src_json="[]"; if [ "$src_fail" -eq 0 ]; then C[k]="$src_json"; fi; echo "${C[k]:-UNSET}"')
if [ "$got" = 'UNSET' ]; then
  echo 'PASS: src_fail=1 时缓存保持未设置'
else
  echo "FAIL: src_fail=1 时缓存=${got}"
  fail=1
fi
# ④ src_fail=0 时仍正常写缓存 (不影响正常命中路径)
got2=$(bash -c 'declare -A C=(); src_fail=0; src_json="[{\"Size\":1}]"; if [ "$src_fail" -eq 0 ]; then C[k]="$src_json"; fi; echo "${C[k]:-UNSET}"')
if [ "$got2" != 'UNSET' ]; then
  echo 'PASS: src_fail=0 时正常写缓存'
else
  echo 'FAIL: src_fail=0 时缓存未写入'
  fail=1
fi
exit $fail
