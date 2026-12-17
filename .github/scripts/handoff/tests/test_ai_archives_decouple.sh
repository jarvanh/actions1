#!/usr/bin/env bash
# 交接 ai-archives 回归（2026-12-13）：解耦总闸 / 打包重试 / 错误留证。
# 端到端跑真实脚本，只替换硬编码路径与外部命令（rclone/docker/services.sh）。
set -uo pipefail
# 被测脚本：默认同目录的 ai-archives.sh，可用 $1 覆盖
SRC="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/ai-archives.sh}"
PASS=0; FAIL=0
ok(){ echo "  PASS: $*"; PASS=$((PASS+1)); }
ng(){ echo "  FAIL: $*"; FAIL=$((FAIL+1)); }

setup_case() { # $1=dir
  T="$1"; rm -rf "$T"; mkdir -p "$T/bin" "$T/payload" "$T/gw/.github/scripts/services" "$T/scripts"
  # 外部命令 stub
  cat > "$T/bin/rclone" <<'EOS'
#!/bin/bash
case "$1" in
  copyto) echo "copyto $2 $3" >> "${RCLONE_LOG:-/dev/null}"; exit 0 ;;
  cat)    exit 1 ;;
  rcat)   cat >/dev/null 2>&1; exit 0 ;;
  copyto) exit 0 ;;
  deletefile) exit 0 ;;
  *) exit 0 ;;
esac
EOS
  printf '#!/bin/bash\nexit 0\n' > "$T/bin/docker"
  chmod +x "$T/bin/rclone" "$T/bin/docker"
  printf '#!/bin/bash\nexit 0\n' > "$T/gw/.github/scripts/services/services.sh"
  # 假打包脚本：产物必须是合法 tar.gz（脚本会 tar -tzf 校验投放）
  mkdir -p "$T/paid"; echo "probe" > "$T/paid/x.txt"
  cat > "$T/scripts/noop-tar.sh" <<EOS
#!/bin/bash
[ -n "\$1" ] || exit 2
tar czf "\$1" -C "$T/paid" x.txt || exit 1
EOS
  chmod +x "$T/scripts/noop-tar.sh"
  # 后端包：首次失败(可选)后成功
  cat > "$T/scripts/backend.sh" <<EOS
#!/bin/bash
C="$T/backend-attempts"; n=\$(cat "\$C" 2>/dev/null || echo 0); n=\$((n+1)); echo \$n > "\$C"
if [ "\${FAIL_BACKEND:-0}" = 1 ] && [ "\$n" -lt "\${FAIL_BACKEND_TIMES:-99}" ]; then exit 1; fi
bash "$T/scripts/noop-tar.sh" "\$1"
EOS
  printf '#!/bin/bash\nexit 4\n' > "$T/scripts/z2a-fail.sh"   # 模拟 12-13 SQLite 校验失败
  printf '#!/bin/bash\nbash "%s/scripts/noop-tar.sh" "$1"\n' "$T" > "$T/scripts/rsstt-ok.sh"
  chmod +x "$T/scripts/"*.sh
  # 被测脚本副本：替换硬编码路径
  sed -e "s#/tmp/handoff-ai-payload#$T/payload#g" \
      -e "s#/tmp/active-ai-backend.env#$T/active.env#g" \
      -e "s#/tmp/handoff-ai-archives.log#$T/archives.log#g" \
      -e "s#/tmp/handoff-ai-archives.ok#$T/archives.ok#g" \
      -e "s#/tmp/create-cliproxyapi-archive.sh#$T/scripts/backend.sh#g" \
      -e "s#/tmp/create-rsstt-archive.sh#$T/scripts/rsstt-ok.sh#g" \
      -e "s#/tmp/create-zcode2api-data-archive.sh#$T/scripts/z2a-fail.sh#g" \
      -e "s#/tmp/CLIProxyAPI-early.tar.gz#$T/CLIProxyAPI-early.tar.gz#g" \
      -e "s#/tmp/rsstt-early.tar.gz#$T/rsstt-early.tar.gz#g" \
      -e "s#/tmp/z2a-early.tar.gz#$T/z2a-early.tar.gz#g" \
      "$SRC" > "$T/ai-archives.sh"
  cp "$(dirname "$SRC")/protocol.sh" "$T/protocol.sh"
  printf 'cliproxyapi' > "$T/active.env"   # ACTIVE_BACKEND=cliproxyapi 需要的 env 格式见下
  printf 'ACTIVE_BACKEND=cliproxyapi\n' > "$T/active.env"
}

run_case() { # $1=dir
  ( cd "$1" && PATH="$1/bin:$PATH" RCLONE_LOG="$1/rclone.log" GITHUB_WORKSPACE="$1/gw" GITHUB_RUN_ID=999 \
      HANDOFF_RSYNC_PORT=8730 bash "$1/ai-archives.sh" >/dev/null 2>&1 )
  echo "  rc=$? backend.rc=$(cat "$1/payload/backend.rc" 2>/dev/null || echo MISSING)" \
       "rsstt.rc=$(cat "$1/payload/rsstt.rc" 2>/dev/null || echo MISSING)" \
       "z2a.rc=$(cat "$1/payload/z2a.rc" 2>/dev/null || echo MISSING)" \
       "marker=$([ -f "$1/archives.ok" ] && echo yes || echo no)"
}

echo "== 场景A：后端包成功 + z2a 失败（复现 12-13）=="
setup_case /tmp/handoff-test/A; run_case /tmp/handoff-test/A
[ "$(cat /tmp/handoff-test/A/payload/backend.rc)" = 0 ] && ok "backend.rc=0 不被 z2a 拖累" || ng "backend.rc 应为 0"
[ "$(cat /tmp/handoff-test/A/payload/z2a.rc)" = 1 ] && ok "z2a.rc=1 如实记录" || ng "z2a.rc 应为 1"
[ -f /tmp/handoff-test/A/archives.ok ] && ok "旁路失败仍写 ai.json marker" || ng "marker 应已写"
grep -q "ai-gateway/cliproxyapi.tar.gz" /tmp/handoff-test/A/rclone.log && ok "cliproxyapi early 投递权威路径" || ng "cliproxyapi 未投到 ai-gateway/"
grep -q "旁路数据未直传就绪" /tmp/handoff-test/A/archives.log && ok "解耦告警已记录" || ng "缺少解耦告警"
grep -q "z2a\|archive_upload" /tmp/handoff-test/A/archives.log && ok "打包错误已留证" || ng "缺少打包日志"

echo "== 场景B：后端包彻底失败 =="
setup_case /tmp/handoff-test/B; FAIL_BACKEND=1 run_case /tmp/handoff-test/B
[ "$(cat /tmp/handoff-test/B/payload/backend.rc)" = 1 ] && ok "backend.rc=1 正确" || ng "backend.rc 应为 1"
[ ! -f /tmp/handoff-test/B/archives.ok ] && ok "关键失败不写 marker" || ng "marker 不该写"

echo "== 场景C：后端包首败二成（重试）=="
setup_case /tmp/handoff-test/C; FAIL_BACKEND=1 FAIL_BACKEND_TIMES=1 run_case /tmp/handoff-test/C
[ "$(cat /tmp/handoff-test/C/payload/backend.rc)" = 0 ] && ok "重试后成功 backend.rc=0" || ng "重试未生效"
grep -q "2s 后重试" /tmp/handoff-test/C/archives.log && ok "重试日志可见" || ng "缺少重试日志"

echo "== 结果: $PASS PASS / $FAIL FAIL =="
[ "$FAIL" = 0 ]
