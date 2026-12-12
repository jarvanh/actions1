#!/usr/bin/env bash
# 拒收归因专项含多次大文件上传, 40min 实测在 A 组(单 18MiB/21min)后超时。
# 要求 diag workflow timeout >= 90min, 保证 A/B/C 三组 + 等待 + 重启能跑完。
set -u
WF="$(cd "$(dirname "$0")" && pwd)/../../../workflows/openlist-diag.yml"
v=$(grep -m1 'timeout-minutes:' "$WF" | grep -oE '[0-9]+')
if [ -n "$v" ] && [ "$v" -ge 90 ]; then echo "PASS: diag timeout=${v}min >= 90"; exit 0; fi
echo "FAIL: diag timeout=${v:-missing} < 90"; exit 1
