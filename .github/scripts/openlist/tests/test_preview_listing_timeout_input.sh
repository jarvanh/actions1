#!/usr/bin/env bash
# 回归: 预览 workflow 必须把 listing_timeout 输入传到 OPENLIST_PREVIEW_LISTING_TIMEOUT。
# 背景: onedrive:backup 在默认 240s 下稳定列举超时(unknown), 需要隔离分支可用
# 900s 输入做定向长超时验证; 生产默认必须仍是 240s。
set -u
SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
PROJ="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
WF="$PROJ/.github/workflows/openlist-preview.yml"
fail=0
if grep -q 'listing_timeout:' "$WF" && grep -q "default: \"240s\"" "$WF"; then
  echo 'PASS: listing_timeout 输入存在且默认 240s'; else echo 'FAIL: listing_timeout 输入/默认缺失'; fail=1; fi
if grep -q "OPENLIST_PREVIEW_LISTING_TIMEOUT: \${{ inputs.listing_timeout || '240s' }}" "$WF"; then
  echo 'PASS: 输入已传到 OPENLIST_PREVIEW_LISTING_TIMEOUT 且有兜底'; else echo 'FAIL: 超时环境变量未正确传递'; fail=1; fi
if grep -q 'OPENLIST_PREVIEW_LISTING_TIMEOUT:-240s' "$PROJ/.github/scripts/openlist/task_preview.sh"; then
  echo 'PASS: 脚本层仍有 240s 默认(不改生产行为)'; else echo 'FAIL: 脚本默认被改动'; fail=1; fi
exit $fail
