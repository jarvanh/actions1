#!/bin/bash
# 状态面默认远端必须是 Dropbox，onedrive: 只允许 read-only。
# 背景: 2026-12-10 审计发现 sync_marker.sh/sync_trend.sh/file_split.sh 默认向
# onedrive:/logs/... 写 marker/trend/日志，与唯一红线冲突；状态面是系统元数据，
# 不是媒体源，迁移到 Dropbox 后 completion 判据仍可由 marker 判定。
set -u
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); echo "PASS: $1"; }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)
for f in .github/scripts/openlist/sync_marker.sh .github/scripts/openlist/sync_trend.sh .github/scripts/openlist/file_split.sh; do
  path="$ROOT/$f"
  if grep -qE 'SYNC_STATE_DIR=.*onedrive:|TREND_FILE=.*onedrive:|REMOTE_LOG_DIR=.*onedrive:' "$path"; then
    bad "$f 仍默认写 onedrive"
  else
    ok "$f 不再默认写 onedrive"
  fi
done
if grep -q 'OPENLIST_SPLIT_KEEP_SOURCE: "1"' "$ROOT/.github/workflows/openlist.yml"; then
  ok 'KEEP_SOURCE 生产硬闸仍在'
else
  bad 'KEEP_SOURCE 生产硬闸丢失'
fi
echo "TOTAL PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
