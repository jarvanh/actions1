#!/usr/bin/env bash
# openclaw 工作流「Run AI API gateway」步骤本体（2026-10-30 原样搬移自 yml，零逻辑改动）。
# 外置背景：workflow 文件 2026-10-29（f08b15f）起突破 GitHub workflow 500KB
#（=512,000 字节）上限 —— 按 .github/scripts/services/ 同款模式给 yml 减重。
# 与 yml 薄包装的接口：
#   入口 env（步骤 env 注入）：AI_BACKEND_INPUT / TELEGRAM_BOT_TOKEN(_ALERT) /
#     TELEGRAM_CHAT_ID(_ALERT) / TG_RUN_URL / GITHUB_WORKSPACE
#   落盘契约：/tmp/active-ai-backend.env（BACKEND_STATE，下游通知读取）、
#     /tmp/upstream-rc-*（P5b 等齐门，上游六脚本的标记）
# 调用方用 `bash -eo pipefail`（= GitHub run: 默认语义）；体内Barrier 段自带
# set +e（等齐轮询）与 set -euo pipefail（部署段），失败语义与原 run 块一致。
# 注：compose heredoc 原本靠 `sed 's/^          //'` 剥 run-block 缩进，
# 外置后内容天然顶格，该 sed 成为无害 no-op，保留以防口径漂移。

# ── 2026-11-01 OmniRoute 通知补齐（主人：就绪/失败通知要全部网关都有）──
# 此前本脚本的「已就绪」全是 job 日志 echo，不发 TG —— 七网关里唯一漏网。
# 补三路通知（alert 档、title+footer，与 run-workbuddy.sh 等六脚本同口径）：
#   🟢 就绪 / ⚠️ 降级（附回退原因）/ ❌ 全败或 pinned 失败。版式真源：docs/telegram-notify.md。
_ai_tg_avail() { [ -n "${TELEGRAM_BOT_TOKEN:-}" ] && [ -n "${TELEGRAM_CHAT_ID:-}" ]; }
# tg_add_title/tg_add_kv 在下方各通知点由**父 shell**直接调用，必须顶层 source 一次；
# 只在 _ai_notify 的子 shell 里 source 对父 shell 函数表不可见 —— 503b30b 首次部署即
# 因此在就绪通知点 exit 127（bash -e），把 ensure ai-api 一起打死（2026-11-01
# ai-api 530/1033 事故根因，被步骤级 continue-on-error 掩盖成 success）。
# shellcheck disable=SC1091
source "${GITHUB_WORKSPACE}/.github/scripts/telegram/tg_notify.sh" 2>/dev/null || true
# 2026-11-18 档位收紧（规范 · 档位判定）：tier 按分支传——
# ❌ 未就绪 / ⚠️ 降级回退 → alert；🟢 已就绪 / 🟡 健康检查未通过（等即可）→ 普通档。
# 缺省 alert（保守默认），调用点应显式传。
_ai_notify() {
  local _tier="${1-alert}"
  _ai_tg_avail || return 0
  # 真源已在顶层 source 一次；函数体内不再 source（子 shell 陷阱见规范 ·
  # 通知函数的正确接法）——子 shell 里 source 会还原调用点对 send_tg 的覆写。
  ( tg_add_footer _ai_m && send_tg "$_ai_m" "$_tier" ) \
    || echo "::warning::OmniRoute TG 通知发送失败（不影响任务）"
}

# ── 2026-10-30 P5b：上游并行拉起汇合门（屏障）──
# workbuddy/trae2api/zcode2api/qingyan 已改后台部署（rc → /tmp/upstream-rc-*）。
# 此处等齐（上限 480s）才开始部署 OmniRoute —— 守住「上游先于代理」的启动
# 顺序（主人原则）。全健康 → 正常；有失败/超时 → 渠道降级照常部署（与原
# 串行语义一致：上游失败不阻断 AI 网关，失败详情由各步骤 TG 告警与下方日志承担）。
# ── 2026-10-31 P5b 契约拆分 ──
# rc 语义收紧为「服务已监听」：各上游脚本在端口就绪判定点直写 rc，签到/积分收割/
# 端到端自检/TG 通知等收尾段全部移到 rc 之后。旧契约 rc 压在整段流程末尾，
# 实测被收尾段（autoclaw 签到+收割最慢）拖到 480s 上限才放行 —— OmniRoute 每轮
# 白等 ~8 分钟（run 41129523878 实锤，三轮 gateway 步骤 533/536/538s 恒定）。
# 本屏障的等待/降级语义不变：rc=0 视为就绪，非 0/缺席按渠道降级照常部署。
# 代价（已知并接受）：自检未跑完时 OmniRoute 即开始接入，个别渠道首请求可能
# 撞上未预热/自检失败的上游 —— 由 OmniRoute 自身 circuit breaker 兜底，
# 与「自检失败也照常部署」的旧降级路径同性质，只是时间点提前。
_up_names="workbuddy trae2api zcode2api qingyan autoclaw qoder2api"
# 2026-11-02 屏障加固：主等待 = 全齐或 480s 上限不变；新增「5/6 就绪 + 60s 宽限」
# 提前放行 —— 单个上游 rc 缺席（脚本 bug / 早退未写兜底 rc，run 41294902778 即
# autoclaw 内联版从未写 rc）不再把其余五个全拖满 480s。宽限后仍缺席的按缺席口径
# 降级放行（渠道可能降级，照常部署），语义与超时路径一致。
# 2026-11-15（修复 B）：交接轮上限缩到 240s（宽限 30s）——上游派发已在 ai-priority
# 步改真并行，正常 1-2 分钟内全部就绪；480s 是为「串行慢」时代留的余量，交接时
# 它直接叠加在下线时长上（run 43707372232：6 rc 实际秒级到齐，等齐门白等到上限）。
# 普通轮维持 480s 不动（early-dispatch 后台化架构不变，非本修复范围）。
if [ -f /tmp/openclaw-handoff/successor-run-id ]; then
  _p5b_max=240; _p5b_grace=30
  echo "🔀 [P5b] 交接轮：上限 ${_p5b_max}s、宽限 ${_p5b_grace}s"
else
  _p5b_max=480; _p5b_grace=60
fi
_up_deadline=$(( $(date +%s) + _p5b_max ))
_up_grace_deadline=""
while [ "$(date +%s)" -lt "$_up_deadline" ]; do
  _up_done=0
  for _u in $_up_names; do
    if [ -f "/tmp/upstream-rc-$_u" ]; then _up_done=$((_up_done+1)); fi
  done
  if [ "$_up_done" -eq 6 ]; then break; fi
  # 5/6 到齐且宽限死线未定 → 设定宽限死线（60s 后放行）
  if [ "$_up_done" -eq 5 ] && [ -z "$_up_grace_deadline" ]; then
    _up_grace_deadline=$(( $(date +%s) + _p5b_grace ))
    echo "⏳ [P5b] 5/6 上游就绪，余下 1 个宽限 ${_p5b_grace}s（到点按缺席降级放行）"
  fi
  if [ -n "$_up_grace_deadline" ] && [ "$(date +%s)" -ge "$_up_grace_deadline" ]; then
    echo "⚠️ [P5b] 宽限 ${_p5b_grace}s 内最后 1 个上游仍未出 rc，提前放行"
    break
  fi
  sleep 2
done
for _u in $_up_names; do
  if [ -f "/tmp/upstream-rc-$_u" ]; then
    _up_rc="$(cat "/tmp/upstream-rc-$_u")"
    if [ "$_up_rc" = "0" ]; then
      echo "✅ [P5b] 上游 $_u 就绪"
    else
      echo "⚠️ [P5b] 上游 $_u 退出码 $_up_rc（渠道降级，OmniRoute 照常部署）"
    fi
    tail -n 8 "/opt/logs/upstream-$_u.log" 2>/dev/null | sed 's/^/    │ /' || true
  else
    echo "⚠️ [P5b] 上游 $_u 未在 ${_p5b_max}s 内完成（照常部署，渠道可能降级）"
  fi
done

set -euo pipefail

# 2026-12-17: 统一归档 manifest 库（与 restore_* 共用一套 publish/fetch 契约）
_AL_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/archive-lib.sh"
if [ -f "$_AL_LIB" ]; then . "$_AL_LIB"; fi

# 2026-10-11 网关迁移：CliRelay（compose 全栈）/ CLIProxyAPI（回退）→ OmniRoute 单后端。
# 部署形态：/home/runner/omniroute（compose + .env 密钥）+ 命名卷 omniroute_omniroute-data
# （storage.sqlite：全部渠道/入站 key/combo；server.env：STORAGE_ENCRYPTION_KEY）。
# 灾备 = Dropbox OmniRoute.tar.gz 一起恢复这两样。旧链路归档的处置：
# CliRelay.tar.gz 由生产侧归档循环在备用容器存活期间继续刷新（备用网关口径），
# CLIProxyAPI.tar.gz 为历史快照不再刷新 —— DR workflow 均不再消费，仅作手动回滚素材。
# 本机渠道上游（workbuddy 8318 / zcode2api 8319 / qingyan 8320 / trae 7864）
# 由 extra_hosts host.docker.internal:host-gateway 回连。
echo "Configuring AI API gateway: requested backend = ${AI_BACKEND_INPUT:-auto} (port 20128)..."
mkdir -p ~/.openclaw/ai-gateway/omniroute ~/.openclaw/logs

BACKEND_STATE=/tmp/active-ai-backend.env
# 2026-12-06 治本：后端粘性状态的持久真源放 Dropbox（跨 VM 重置存活），
# /tmp 那份仅作本轮下游消费的镜像。新 VM 冷启动时 /tmp 为空 → 从持久区继承
# 上一轮生效后端，避免 auto 无条件回落 OmniRoute（revert「应继续 CliRelay」）。
BACKEND_STATE_PERSIST=/dropbox/self-hosted/ai-gateway/active-backend.env
: > "$BACKEND_STATE"

OMNIROUTE_DIR="${OMNIROUTE_DIR:-}"
if [ -z "$OMNIROUTE_DIR" ]; then
  if [ -d "$HOME/.openclaw/ai-gateway/omniroute" ]; then
    OMNIROUTE_DIR="$HOME/.openclaw/ai-gateway/omniroute"
  else
    OMNIROUTE_DIR=/home/runner/omniroute
  fi
fi
OMNIROUTE_TAR=/tmp/OmniRoute.tar.gz
if rclone lsf dropbox:self-hosted/ai-gateway/omniroute.tar.gz >/dev/null 2>&1; then
  OMNIROUTE_ARCHIVE="dropbox:self-hosted/ai-gateway/omniroute.tar.gz"
else
  OMNIROUTE_ARCHIVE="dropbox:self-hosted/OmniRoute.tar.gz"
fi
# 2026-11-07（主人拍板）：每次部署拉最新版。所有路径的镜像引用恒为
# :latest（不 pin 具体 tag），启动时显式 compose pull 强制刷新 :latest；
# 云端归档/交接部署目录可能残留旧 pin（如 3.8.52、本地 patched tag），
# 启动前统一归一化成官方 :latest（见 normalize_omniroute_image）。
# helper 容器与 bootstrap 走同一个 :latest，归档侧从 compose 读到的也是它。
OMNIROUTE_IMAGE="diegosouzapw/omniroute:latest"
OMNIROUTE_VOLUME="omniroute_omniroute-data"
# 恢复路径观测标记：ARCHIVE_PRESENT=探测通过；ARCHIVE_SEEN=确认云端归档存在
# （bootstrap 告警判据——归档存在却没恢复成 = 数据事故，见 restore 失败分支）
OMNIROUTE_ARCHIVE_PRESENT=0
OMNIROUTE_ARCHIVE_SEEN=0

cleanup_archive_workdir() {
  rm -f /tmp/OmniRoute.tar.gz 2>/dev/null || true
  rm -rf /tmp/omniroute-restore 2>/dev/null || true
}
free_kb() { df -Pk "${1:-/tmp}" | awk 'NR==2 {print $4}'; }
require_free_kb() {
  local path="$1" min_kb="$2" label="$3"
  local avail
  avail=$(free_kb "$path")
  if [ "${avail:-0}" -lt "$min_kb" ]; then
    echo "❌ ${label}: insufficient free space at ${path}. available=${avail}KB required=${min_kb}KB" >&2
    exit 1
  fi
  echo "✅ ${label}: free space ok at ${path}. available=${avail}KB required=${min_kb}KB"
}

wait_api_ready() {
  local label="$1"
  local tries="${2:-120}"
  local code
  for i in $(seq 1 "$tries"); do
    code=$(curl -s --connect-timeout 2 -o /dev/null -w "%{http_code}" http://127.0.0.1:20128/healthz || true)
    # 只有 2xx/3xx 才算就绪：5xx 说明进程在但后端不可用，判绿会让降级链和告警全部失效。
    if [ -n "$code" ] && [ "$code" -ge 200 ] && [ "$code" -lt 400 ]; then
      echo "✅ [$label] OmniRoute 已就绪 (HTTP ${code})"
      return 0
    fi
    echo "⏳ [$label] 等待中... ${i}/${tries}"
    sleep 2
  done
  return 1
}

fetch_via_prefetch() {
  # 2026-10-29（B2）：Prefetch 步骤 .part→mv→rc 协议的收货函数。
  # 用法: fetch_via_prefetch <Name> <dest>；命中 = 返回 0 且产物已 mv 到 dest。
  # 与后置 ZCode 恢复步骤的同名函数互为副本（分处不同 step 无法共享定义，
  # 改一处必须两处同改 —— 同 wb_stop_notify 的双份实现口径）。
  local name="$1" dest="$2" key pf_dir rc pid waited
  key="$(printf '%s' "$name" | tr 'A-Z' 'a-z')"
  pf_dir="/tmp/openclaw-prefetch"
  [ -f "$pf_dir/${key}-tar.pid" ] || return 1
  waited=0
  while [ ! -f "$pf_dir/${key}-tar.rc" ] && [ "$waited" -lt 600 ]; do
    pid="$(cat "$pf_dir/${key}-tar.pid" 2>/dev/null | tr -dc '0-9')"
    [ -n "$pid" ] || break
    kill -0 "$pid" 2>/dev/null || break
    sleep 2
    waited=$((waited + 2))
  done
  rc="$(cat "$pf_dir/${key}-tar.rc" 2>/dev/null || echo none)"
  if [ "$rc" = "0" ] && [ -s "$pf_dir/${name}.tar.gz" ]; then
    mv "$pf_dir/${name}.tar.gz" "$dest"
    rm -f "$pf_dir/${name}.tar.gz.part" "$pf_dir/${key}-tar.rc" "$pf_dir/${key}-tar.pid" 2>/dev/null || true
    echo "✅ ${name}.tar.gz prefetch 命中（等待 ${waited}s）"
    return 0
  fi
  rm -f "$pf_dir/${name}.tar.gz.part" 2>/dev/null || true
  echo "⚠️ ${name}.tar.gz prefetch 未命中（rc=${rc}），回落同步下载"
  return 1
}

# ---------- OmniRoute 镜像口径：任何来源的 compose 都必须是官方 :latest ----------
# 2026-12-02（主人拍板）：OmniRoute 只跑官方 latest。部署目录有两个来源：
#   · Dropbox 归档恢复（原先只在这条分支里归一化）
#   · 交接快路径 ai-payload-fetch：直接把旧 runner 的 /home/runner/omniroute
#     原样拷来，restore_omniroute_data 走「已就绪」短路 —— 归一化不执行。
# 12-01 的本地自建 tag（omniroute:3.8.54-patched）被旧 sed 写成裸
# omniroute:latest 后，正是沿这条快路径一轮轮传下去，导致每轮 pull/up 失败。
# 因此改成 start_omniroute 每次启动前无条件归一化（幂等，兼容引号/行尾注释），
# 两条路径都覆盖；真正拉取最新仍由 start_omniroute 的 compose pull 负责。
normalize_omniroute_image() {
  local f="$OMNIROUTE_DIR/docker-compose.yml"
  [ -f "$f" ] || return 0
  python3 - "$f" <<'PY'
import re
import sys

path = sys.argv[1]
with open(path, encoding='utf-8') as fh:
    lines = fh.readlines()
pattern = re.compile(r'^(\s*image:\s*)(["\']?)([^"\'\s#]+)\2([ \t]*(?:#.*)?)$')
matched = 0
changed = 0
for i, line in enumerate(lines):
    raw = line.rstrip('\n')
    m = pattern.match(raw)
    if not m or '$' in m.group(3) or 'omniroute' not in m.group(3).lower():
        continue
    matched += 1
    new = m.group(1) + m.group(2) + 'diegosouzapw/omniroute:latest' + m.group(2) + m.group(4)
    if new != raw:
        print('ℹ️ OmniRoute image 归一化: ' + m.group(3) + ' → diegosouzapw/omniroute:latest')
        lines[i] = new + '\n'
        changed += 1
if matched == 0:
    print('⚠️ compose 中未找到 omniroute image 行，保持原样')
elif changed == 0:
    print('ℹ️ OmniRoute image 已是官方 :latest')
with open(path, 'w', encoding='utf-8') as fh:
    fh.writelines(lines)
PY
}

# ---------- OmniRoute 部署目录 + 数据卷恢复（Dropbox 归档优先，缺失则 bootstrap） ----------
restore_omniroute_data() {
  if [ -f "$OMNIROUTE_DIR/docker-compose.yml" ] && [ -f "$OMNIROUTE_DIR/.env" ]; then
    echo "ℹ️ OmniRoute 部署目录已就绪，跳过恢复"
    return 0
  fi
  cleanup_archive_workdir
  require_free_kb /tmp $((2 * 1024 * 1024)) "OmniRoute restore preflight"
  # 探测重试 3 次再定性（与 ~/.openclaw 恢复 2026-10-02 加固同口径）：
  # rclone 瞬时失败被误判成"无归档"会静默 bootstrap 空库——比"恢复失败"更
  # 危险，它连 ARCHIVE_SEEN 标记都立不起来，告警都不会响。
  OMNIROUTE_ARCHIVE_PRESENT=0
  for _probe in 1 2 3; do
    if rclone ls "$OMNIROUTE_ARCHIVE" > /dev/null 2>&1; then
      OMNIROUTE_ARCHIVE_PRESENT=1
      break
    fi
    echo "⚠️ rclone ls 探测归档失败（第 ${_probe}/3 次），15s 后重试..."
    sleep 15
  done
  if [ "$OMNIROUTE_ARCHIVE_PRESENT" != "1" ]; then
    echo "ℹ️ 未找到 AI 网关归档，走全新 bootstrap"
    return 1
  fi
  OMNIROUTE_ARCHIVE_SEEN=1
  echo "📦 找到 AI 网关归档，开始下载校验…"
  # 2026-10-29（B2）：OmniRoute.tar.gz 已在 Prefetch 后台预取，命中则 mv 收货；
  # 未命中/失败回落原同步下载，判据与语义不变。
  if ! fetch_via_prefetch OmniRoute "$OMNIROUTE_TAR"; then
    if ! rclone copyto "$OMNIROUTE_ARCHIVE" "$OMNIROUTE_TAR"; then
      echo "⚠️ AI 网关归档下载失败，走全新 bootstrap"
      cleanup_archive_workdir
      return 1
    fi
  fi
  local archive_kb actual_size
  archive_kb=$(du -sk "$OMNIROUTE_TAR" | awk '{print $1}')
  if [ -z "${archive_kb:-}" ] || [ "$archive_kb" -le 0 ]; then
    echo "❌ AI 网关归档 preflight：无法计算归档大小" >&2
    exit 1
  fi
  echo "AI 网关归档大小: ${archive_kb}KB"
  require_free_kb /tmp $((archive_kb * 3 + 512 * 1024)) "AI gateway extract preflight"
  local min_size=$((1024 * 1024))
  actual_size=$(stat -c%s "$OMNIROUTE_TAR" 2>/dev/null || echo 0)
  if [ "$actual_size" -lt "$min_size" ] || ! tar -tzf "$OMNIROUTE_TAR" >/dev/null 2>&1; then
    echo "⚠️ AI 网关归档校验失败，走全新 bootstrap"
    cleanup_archive_workdir
    return 1
  fi
  rm -rf /tmp/omniroute-restore
  mkdir -p /tmp/omniroute-restore
  tar -xzf "$OMNIROUTE_TAR" -C /tmp/omniroute-restore
  # cleanup_archive_workdir 会 rm -rf /tmp/omniroute-restore，
  # 必须等数据卷恢复消费完 data.tar.gz 之后才能调用，不能放在检查前
  if [ ! -f /tmp/omniroute-restore/docker-compose.yml ] || [ ! -f /tmp/omniroute-restore/.env ]; then
    echo "⚠️ AI 网关归档缺少 docker-compose.yml/.env，走全新 bootstrap"
    cleanup_archive_workdir
    return 1
  fi
  mkdir -p "$OMNIROUTE_DIR"
  cp -a /tmp/omniroute-restore/docker-compose.yml /tmp/omniroute-restore/.env "$OMNIROUTE_DIR/"
  chmod 600 "$OMNIROUTE_DIR/.env"
  # 2026-11-07（主人拍板）：每次部署拉最新版。云端归档里的 compose 可能还
  # pin 着旧 tag（3.8.52 等），恢复后把 image 行统一归一化成官方 :latest，
  # 避免归档把版本钉死；随后 start_omniroute 会 compose pull 刷新到当下最新。
  # 2026-12-02：归一化统一由 normalize_omniroute_image() 负责 —— 它在
  # start_omniroute 开头无条件执行，交接快路径（部署目录直接 rsync 过来、
  # 这里走「已就绪」短路）同样覆盖；此处保留一次调用用于即时落盘。
  normalize_omniroute_image
  # 2026-11-09：定价同步双门控（DB modelsDevSyncEnabled + env）。若归档里的
  # compose 生成于该开关启用前，恢复后会静默回退为禁用 —— 与上方 image 改写
  # 同思路在恢复期规范化补齐。已有该键则跳过（幂等）；CONTEXT 行缺失时退
  # environment: 锚点。两锚点都无（compose 结构异常）保持原样，不影响启动。
  if ! grep -qE '^[[:space:]]*PRICING_SYNC_ENABLED:' "$OMNIROUTE_DIR/docker-compose.yml"; then
    awk '
      !done && /^[[:space:]]*CONTEXT_WINDOW_RECONCILE_INTERVAL:/ { print; print "      PRICING_SYNC_ENABLED: \"true\""; done=1; next }
      !done && /^    environment:/ { print; print "      PRICING_SYNC_ENABLED: \"true\""; done=1; next }
      { print }
    ' "$OMNIROUTE_DIR/docker-compose.yml" > "$OMNIROUTE_DIR/docker-compose.yml.tmp" \
      && mv -f "$OMNIROUTE_DIR/docker-compose.yml.tmp" "$OMNIROUTE_DIR/docker-compose.yml" \
      && echo "ℹ️ 已在恢复的 compose 中补上 PRICING_SYNC_ENABLED=true"
  fi
  # 数据卷恢复：归档内 data.tar.gz → docker 卷。server.env（STORAGE_ENCRYPTION_KEY）
  # 与 storage.sqlite 必须同代，否则存量 key 解不开 —— 二者同一份归档，天然同代。
  # storage-backup.sqlite（归档侧 sqlite 在线一致性备份）优先于活库三件套。
  if [ -f /tmp/omniroute-restore/data.tar.gz ]; then
    # 2026-11-09 事故根治（防线 1）：卷里已有 integrity ok 的活库时，绝不拿归档覆盖。
    # 归档本就由活库快照生成，活库永远不比归档旧；无条件覆盖是「面板刚改的配置
    # 被旧快照整体回滚」的直接原因（04:51 事故）。全新 runner 的卷是空的，正常恢复。
    docker volume create "$OMNIROUTE_VOLUME" >/dev/null
    if docker run --rm --user root -v "$OMNIROUTE_VOLUME:/target:ro" "$OMNIROUTE_IMAGE" \
      node -e "const D=require('better-sqlite3');const db=new D('/target/storage.sqlite',{readonly:true});const r=db.prepare('PRAGMA integrity_check').get();process.exit(r&&r.integrity_check==='ok'?0:1)" 2>/dev/null; then
      echo "ℹ️ 卷内已有有效活库，跳过归档覆盖（避免旧档回滚新配置）"
      cleanup_archive_workdir
      return 0
    fi
    # 防线 2：坏档绝不覆盖。先在本地解包校验 sqlite 文件头 + integrity_check，
    # 全零坏库 / 撕裂库 / 缺 server.env 一律拒绝恢复并告警（上层走 bootstrap 兜底）。
    verify_dir=/tmp/omniroute-restore/verify
    rm -rf "$verify_dir"; mkdir -p "$verify_dir"
    if ! tar -xzf /tmp/omniroute-restore/data.tar.gz -C "$verify_dir" storage-backup.sqlite server.env 2>/dev/null; then
      echo "❌ OmniRoute 归档缺 storage-backup.sqlite/server.env 或解包失败，拒绝恢复"
      cleanup_archive_workdir
      return 1
    fi
    if ! python3 -c "import sqlite3,sys;f=open(sys.argv[1],'rb');h=f.read(16);f.close();assert h==b'SQLite format 3\x00','bad header';db=sqlite3.connect(sys.argv[1]);r=db.execute('PRAGMA integrity_check').fetchone();assert r and r[0]=='ok','bad integrity: '+str(r)" "$verify_dir/storage-backup.sqlite"; then
      echo "❌ OmniRoute 归档内 storage-backup.sqlite 校验失败（全零 / 撕裂 / 坏库），拒绝恢复"
      cleanup_archive_workdir
      return 1
    fi
    rm -rf "$verify_dir"
    docker run --rm --user root -v "$OMNIROUTE_VOLUME:/target" -v /tmp/omniroute-restore:/src:ro \
      "$OMNIROUTE_IMAGE" sh -c '
        tar xzf /src/data.tar.gz -C /target
        if [ -f /target/storage-backup.sqlite ]; then
          mv -f /target/storage-backup.sqlite /target/storage.sqlite
          rm -f /target/storage.sqlite-wal /target/storage.sqlite-shm
        fi
        find /target -name "._*" -delete 2>/dev/null || true
        chown -R 1000:1000 /target'
    echo "✅ OmniRoute 数据卷已恢复"
  else
    echo "⚠️ 归档内无 data.tar.gz（纯部署目录），数据卷留空"
  fi
  echo "=== restored OmniRoute tree ==="
  find "$OMNIROUTE_DIR" -maxdepth 2 | sort || true
  cleanup_archive_workdir
  return 0
}

# ---------- 全新 bootstrap（无归档时）：生成 compose + 随机密钥，空库起服 ----------
# 空库 = 无渠道无入站 key，客户端会 401 —— 仅用于首次冷启动兜底；首轮 Final
# Archive 会把这份空库打包上传，之后每次重建都走归档恢复路径。
# compose 内容经 sed 剥掉 run-block 的 10 空格缩进后再落盘（heredoc 无法用 <<- 剥空格）；
# 2026-10-30 外置后 heredoc 天然顶格，sed 成为无害 no-op（保留防口径漂移）。
bootstrap_omniroute() {
  echo "🔄 Bootstrapping fresh OmniRoute deployment..."
  mkdir -p "$OMNIROUTE_DIR"
  cat <<'OMNIROUTE_COMPOSE_EOF' | sed 's/^          //' > "$OMNIROUTE_DIR/docker-compose.yml"
services:
  omniroute:
    image: diegosouzapw/omniroute:latest
    container_name: omniroute
    restart: unless-stopped
    stop_grace_period: 40s
    # 2026-11-27: raise CPU weight under contention (4-core runner, archive spikes load to 7+).
    # Default cpu_shares=1024; 4096 gives ~4x share when CPU is saturated. No hard cap: idle cores still usable.
    cpu_shares: 4096
    ports:
      - "127.0.0.1:20128:20128"
    env_file: .env
    environment:
      PORT: 20128
      OMNIROUTE_MEMORY_MB: "4096"
      BASE_URL: http://omniroute:20128
      AUTH_COOKIE_SECURE: "true"
      # 上下文窗口自动校正（auto:discovery）周期：24h 扫描上游同步缓存，
      # 上游 /v1/models 报窗口（context_length 等字段）→ 自动写 auto override；
      # model_context_overrides 里的 manual 行永不覆盖（跳过）。设 0 可关闭。
      CONTEXT_WINDOW_RECONCILE_INTERVAL: "86400"
      # ---- 定价同步（2026-11-09 主人要求启用）----
      # UI「定价同步」开关是双门控：DB settings.modelsDevSyncEnabled + 本 env，
      # 缺 env 即显示「已禁用」。默认周期 86400s（24h），数据源 litellm。
      PRICING_SYNC_ENABLED: "true"
      # ---- 长上下文容忍度（2026-10-12，按实测调；与 CliRelay 时代同口径）----
      # runner-autoclaw 承接 40 万 token 级上下文：上游实测 96 万字符
      # 请求 61s、常规长请求 25~27s。默认首事件 readiness 80s + provider
      # 失败计数（DEGRADED=7 / OPEN=15）会把「慢」判成「坏」，OmniRoute
      # 侧刷屏 "[503] circuit breaker is open (reset after 7s/11s)"。
      # 数值全部按实测延迟量级给，不拍脑袋。
      # ---- 慢透传容差（2026-10-12 二次调，见 docs/openclaw.md）----
      # direct response-start 的 30s 闸比 SSE readiness 更前置：workbuddy
      # (8318) 长上下文实测 24~85s 才出响应头，11 次 30s 超时靠重试救回，
      # 却全计入 provider 失败计数并沿 combo 传染 autoclaw 熔断。
      # 总口径对齐 CliRelay main-api-read-timeout-seconds=1800
      # 与官方推荐 "Long-running code generation: REQUEST_TIMEOUT_MS=900000"
      REQUEST_TIMEOUT_MS: "1800000"
      OMNIROUTE_DIRECT_HEADERS_TIMEOUT_MS: "150000"
      OMNIROUTE_DIRECT_RESPONSE_RETRY_TIMEOUT_MS: "600000"
      STREAM_READINESS_TIMEOUT_MS: "600000"
      STREAM_READINESS_MAX_TIMEOUT_MS: "900000"
      OMNIROUTE_AGENT_GOAL_READINESS_MAX_TIMEOUT_MS: "900000"
      # 流式总寿命：镜像默认 1260000（21min）短于 CliRelay 1800s，长任务会在
      # 第 21 分钟被砍 → 显式设 1800s 对齐（0=禁用，这里不用）。
      STREAM_ACTIVE_TIMEOUT_MS: "1800000"
      FETCH_TIMEOUT_MS: "1800000"
      STREAM_IDLE_TIMEOUT_MS: "1800000"
      # API-key provider 熔断（autoclaw / zcode2api 均属此类）
      OMNIROUTE_CIRCUIT_BREAKER_API_KEY_THRESHOLD: "30"
      OMNIROUTE_CIRCUIT_BREAKER_API_KEY_RESET_MS: "60000"
      OMNIROUTE_PROVIDER_BREAKER_API_KEY_FAILURE_THRESHOLD: "60"
      OMNIROUTE_PROVIDER_BREAKER_API_KEY_DEGRADATION_THRESHOLD: "20"
      OMNIROUTE_PROVIDER_BREAKER_API_KEY_COOLDOWN_MS: "180000"
      OMNIROUTE_PROVIDER_BREAKER_API_KEY_MAX_BACKOFF_MULTIPLIER: "2"
    extra_hosts:
      - "host.docker.internal:host-gateway"
    volumes:
      - omniroute-data:/app/data
    healthcheck:
      test: ["CMD-SHELL", "node -e \"fetch('http://127.0.0.1:20128/healthz').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))\""]
      interval: 60s
      timeout: 15s
      start_period: 120s
      retries: 5
    logging:
      driver: json-file
      options:
        max-size: "50m"
        max-file: "5"

volumes:
  omniroute-data:
OMNIROUTE_COMPOSE_EOF
  if [ ! -f "$OMNIROUTE_DIR/.env" ]; then
    {
      printf 'JWT_SECRET=%s\n' "$(openssl rand -hex 32)"
      printf 'API_KEY_SECRET=%s\n' "$(openssl rand -hex 32)"
      printf 'INITIAL_PASSWORD=%s\n' "$(openssl rand -base64 18 | tr '+/' '-_' | tr -d '=')"
    } > "$OMNIROUTE_DIR/.env"
  fi
  chmod 600 "$OMNIROUTE_DIR/.env"
  echo "✅ OmniRoute 部署目录就绪: $OMNIROUTE_DIR（bootstrap 空库，无渠道/无入站 key）"
}

# ===== 回退后端（2026-10-11 恢复自动降级）：CliRelay 全栈 + CLIProxyAPI 单容器 =====
# 从 dcf418e 迁移提交的父版本移植，改动仅两点：
#   ① 端口统一：官方 compose "8317:8317" → 降级路径 docker run 侧 -p 20128:8317
#     （容器内仍 8317，凭据/配置零改动）；健康检查探测 20128。
#   ② 函数化保持旧语义：归档恢复优先，无效则 bootstrap。
CLIRELAY_DIR="${CLIRELAY_DIR:-}"
if [ -z "$CLIRELAY_DIR" ]; then
  if [ -d "$HOME/.openclaw/ai-gateway/clirelay" ]; then
    CLIRELAY_DIR="$HOME/.openclaw/ai-gateway/clirelay"
  else
    CLIRELAY_DIR=/tmp/local_CliRelay
  fi
fi
CLIRELAY_TAR=/tmp/CliRelay.tar.gz
CLIPROXYAPI_TAR=/tmp/CLIProxyAPI.tar.gz
if rclone lsf dropbox:self-hosted/ai-gateway/clirelay.tar.gz >/dev/null 2>&1; then
  CLIRELAY_ARCHIVE="dropbox:self-hosted/ai-gateway/clirelay.tar.gz"
else
  CLIRELAY_ARCHIVE="dropbox:self-hosted/CliRelay.tar.gz"
fi
COMPOSE="docker compose -p clirelay -f $CLIRELAY_DIR/docker-compose.yml --project-directory $CLIRELAY_DIR"

# CliRelay/CLIProxyAPI 服务 8317（容器内），宿主侧统一映射 20128：
# 健康检查与 OmniRoute 同一探测点，降级后客户端/隧道零改动
wait_clirelay_ready() {
  local label="$1"
  local tries="${2:-120}"
  local code
  for i in $(seq 1 "$tries"); do
    code=$(curl -s --connect-timeout 2 -o /dev/null -w "%{http_code}" http://127.0.0.1:20128/ || true)
    # 同 wait_api_ready：只有 2xx/3xx 才算就绪。
    if [ -n "$code" ] && [ "$code" -ge 200 ] && [ "$code" -lt 400 ]; then
      echo "✅ [$label] 20128 已就绪 (HTTP ${code})"
      return 0
    fi
    echo "⏳ [$label] 等待中... ${i}/${tries}"
    sleep 2
  done
  return 1
}

# ---------- CLIProxyAPI 数据恢复（旧逻辑原样移植，幂等；回退与 bootstrap 共用） ----------
# 以实际挂载目录 /tmp/local_CLIPProxyAPI 为准，且 config.yaml 存在还不够：
# 必须同时按配置推导的「已启用插件 .so 清单」完整才算就绪，否则只补缺文件。
CLIPROXYAPI_RUN_DIR="${CLIPROXYAPI_RUN_DIR:-/tmp/local_CLIPProxyAPI}"

# 以 <dir>/config.yaml 的 plugins.configs 为准，输出「enabled:true 但缺 plugins/<id>.so」的 id；
# 无输出且 rc=0 表示完整；rc=1 表示有缺口（输出 id，或 __no_config__/__bad_config__/__no_plugins_section__）。
cliproxyapi_plugin_gaps() {
  local _dir="${1:-$CLIPROXYAPI_RUN_DIR}"
  python3 - "$_dir" <<'PY' 2>/dev/null || return 1
import os, sys, yaml
d = sys.argv[1]
cfg = os.path.join(d, "config.yaml")
if not os.path.isfile(cfg) or os.path.getsize(cfg) == 0:
    print("__no_config__"); sys.exit(1)
try:
    data = yaml.safe_load(open(cfg, encoding="utf-8")) or {}
except Exception:
    print("__bad_config__"); sys.exit(1)
configs = ((data.get("plugins") or {}).get("configs") or {})
if not isinstance(configs, dict) or not configs:
    print("__no_plugins_section__"); sys.exit(1)
missing = [pid for pid, v in configs.items()
           if isinstance(v, dict) and v.get("enabled")
           and not os.path.isfile(os.path.join(d, "plugins", pid + ".so"))]
if missing:
    print("\n".join(missing)); sys.exit(1)
sys.exit(0)
PY
}

# 2026-12-17: CLIProxyAPI 归档来源统一
#   权威 = dropbox:self-hosted/ai-gateway/cliproxyapi.tar.gz（manifest 校验）
#   legacy 根包仅作只读兜底（已冻结，不再刷新）
_cpa_fetch_archive() {
  local dest="${1:-/tmp/CLIProxyAPI.tar.gz}"
  local canon="dropbox:self-hosted/ai-gateway/cliproxyapi.tar.gz"
  if rclone lsf "$canon" >/dev/null 2>&1; then
    if command -v al_fetch >/dev/null 2>&1; then
      if al_fetch "$canon" "$dest" CLIProxyAPI "config.yaml"; then
        return 0
      fi
      echo "⚠️ 权威包 manifest 校验未通过，尝试无校验直取" >&2
    fi
    if rclone copyto "$canon" "$dest" >/dev/null 2>&1 && tar -tzf "$dest" >/dev/null 2>&1; then
      return 0
    fi
  fi
  if rclone copyto dropbox:self-hosted/CLIProxyAPI.tar.gz "$dest" >/dev/null 2>&1 \
     && tar -tzf "$dest" >/dev/null 2>&1; then
    echo "⚠️ 使用 legacy 根包兜底（已冻结，仅应急）" >&2
    return 0
  fi
  return 1
}

restore_cliproxyapi_data() {
  local _gaps=""
  if [ -f "$CLIPROXYAPI_RUN_DIR/config.yaml" ] && _gaps=$(cliproxyapi_plugin_gaps "$CLIPROXYAPI_RUN_DIR"); then
    echo "ℹ️ CLIProxyAPI 运行目录已就绪（配置与已启用插件 .so 完整），跳过恢复"
    return 0
  fi
  # 有配置、只缺部分插件 → 只从归档补缺失文件，绝不整目录覆盖（旧包会冲掉新配置）
  if [ -f "$CLIPROXYAPI_RUN_DIR/config.yaml" ]; then
    case "${_gaps:-}" in
      __no_config__|__bad_config__|__no_plugins_section__|"") ;;
      *)
        echo "🔧 CLIProxyAPI 运行目录缺启用插件: $(echo "$_gaps" | tr '\n' ' ')，仅补齐缺失文件"
        local _patch_dir _ok=0
        _patch_dir=$(mktemp -d /tmp/cpa-plugin-patch.XXXXXX)
        if fetch_via_prefetch CLIProxyAPI "$CLIPROXYAPI_TAR" \
           && tar -tzf "$CLIPROXYAPI_TAR" >/dev/null 2>&1; then
          tar -xzf "$CLIPROXYAPI_TAR" -C "$_patch_dir" && _ok=1
        elif _cpa_fetch_archive /tmp/CLIProxyAPI.tar.gz; then
          tar -xzf /tmp/CLIProxyAPI.tar.gz -C "$_patch_dir" && _ok=1
        fi
        mkdir -p "$CLIPROXYAPI_RUN_DIR/plugins"
        if [ "$_ok" = 1 ]; then
          local _pid
          for _pid in $_gaps; do
            if [ -f "$_patch_dir/plugins/$_pid.so" ]; then
              cp -a "$_patch_dir/plugins/$_pid.so" "$CLIPROXYAPI_RUN_DIR/plugins/"
              if [ -d "$_patch_dir/plugins/$_pid" ]; then
                mkdir -p "$CLIPROXYAPI_RUN_DIR/plugins/$_pid"
                cp -a "$_patch_dir/plugins/$_pid/." "$CLIPROXYAPI_RUN_DIR/plugins/$_pid/"
              fi
              echo "✅ 已从归档补齐插件 $_pid"
            else
              echo "❌ 归档中也没有 $_pid.so（需人工按官方 release 重拉）"
            fi
          done
        else
          echo "⚠️ 归档不可用，无法补齐缺失插件: $(echo "$_gaps" | tr '\n' ' ')"
        fi
        rm -rf "$_patch_dir" /tmp/CLIProxyAPI.tar.gz
        return 0
        ;;
    esac
  fi
  echo "Configuring local CLIProxyAPI directory with persistent data..."
  cleanup_archive_workdir
  require_free_kb /tmp $((2 * 1024 * 1024)) "CLIProxyAPI restore preflight"
  rm -rf /tmp/local_CLIPProxyAPI
  mkdir -p /tmp/local_CLIPProxyAPI
  local restored=0
  if fetch_via_prefetch CLIProxyAPI "$CLIPROXYAPI_TAR"; then
    echo "⚡ CLIProxyAPI.tar.gz 来自 rsync 直传，跳过 Dropbox"
    actual_size=$(stat -c%s "$CLIPROXYAPI_TAR" 2>/dev/null || echo 0)
    if [ "$actual_size" -ge $((5 * 1024)) ] && tar -tzf "$CLIPROXYAPI_TAR" >/dev/null 2>&1; then
      tar -xzf "$CLIPROXYAPI_TAR" -C /tmp/local_CLIPProxyAPI
      restored=1
    else
      echo "⚠️ rsync CLIProxyAPI 快照校验失败，回落 Dropbox"
    fi
  fi
  if [ "$restored" != 1 ] && _cpa_fetch_archive /tmp/CLIProxyAPI.tar.gz; then
    echo "📦 Found CLIProxyAPI.tar.gz! Downloading and extracting..."
    archive_kb=$(du -sk /tmp/CLIProxyAPI.tar.gz | awk '{print $1}')
    if [ -z "${archive_kb:-}" ] || [ "$archive_kb" -le 0 ]; then
      echo "❌ CLIProxyAPI extract preflight: unable to calculate archive size" >&2
      exit 1
    fi
    echo "CLIProxyAPI.tar.gz 大小: ${archive_kb}KB"
    require_free_kb /tmp $((archive_kb * 3 + 512 * 1024)) "CLIProxyAPI extract preflight"
    local min_size=$((5 * 1024))
    local actual_size
    actual_size=$(stat -c%s /tmp/CLIProxyAPI.tar.gz 2>/dev/null || echo 0)
    if [ "$actual_size" -ge "$min_size" ] && tar -tzf /tmp/CLIProxyAPI.tar.gz >/dev/null 2>&1; then
      tar -xzf /tmp/CLIProxyAPI.tar.gz -C /tmp/local_CLIPProxyAPI
      restored=1
    else
      echo "⚠️ CLIProxyAPI.tar.gz validation failed, skipping archive restore."
    fi
    cleanup_archive_workdir
  elif [ "$restored" != 1 ]; then
    echo "⚠️ No CLIProxyAPI archive found. Falling back to sync from raw directory..."
    rclone copy dropbox:self-hosted/CLIProxyAPI /tmp/local_CLIPProxyAPI \
      --retries 10 \
      --low-level-retries 20 \
      --timeout 1m \
      --contimeout 15s \
      -P || true
  fi
  rm -f "$CLIPROXYAPI_TAR"
  mkdir -p /tmp/local_CLIPProxyAPI/auth-dir /tmp/local_CLIPProxyAPI/logs /tmp/local_CLIPProxyAPI/plugins
  touch /tmp/local_CLIPProxyAPI/config.yaml
  touch /tmp/local_CLIPProxyAPI/stats.json
  echo "=== restored CLIProxyAPI tree ==="
  find /tmp/local_CLIPProxyAPI -maxdepth 3 | sort || true
}

CLIPROXYAPI_DIR="${CLIPROXYAPI_DIR:-}"
if [ -z "$CLIPROXYAPI_DIR" ]; then
  # 2026-12-13：容器实际挂载/写入的是运行目录（旧持久副本目录已下线删除，不再引用）。
  CLIPROXYAPI_DIR="$CLIPROXYAPI_RUN_DIR"
fi

# ---------- CLIProxyAPI 数据 → CliRelay 部署目录（bootstrap 迁移，旧逻辑原样移植） ----------
bootstrap_clirelay_from_cliproxyapi() {
  echo "🔄 Bootstrapping CliRelay deployment from CLIProxyAPI data..."
  rm -rf "$CLIRELAY_DIR"
  mkdir -p "$CLIRELAY_DIR"/auths "$CLIRELAY_DIR"/sql "$CLIRELAY_DIR"/postgres-data "$CLIRELAY_DIR"/redis-data "$CLIRELAY_DIR"/logs "$CLIRELAY_DIR"/data
  if [ -f "$CLIPROXYAPI_DIR/config.yaml" ]; then
    cp -a "$CLIPROXYAPI_DIR/config.yaml" "$CLIRELAY_DIR/config.yaml"
  else
    touch "$CLIRELAY_DIR/config.yaml"
  fi
  if [ -d "$CLIPROXYAPI_DIR/auth-dir" ]; then
    cp -a "$CLIPROXYAPI_DIR/auth-dir/." "$CLIRELAY_DIR/auths/" 2>/dev/null || true
  fi
  find "$CLIRELAY_DIR/auths" -name '._*' -delete 2>/dev/null || true
  curl -fsSL --retry 3 https://raw.githubusercontent.com/kittors/CliRelay/main/docker-compose.yml \
    -o "$CLIRELAY_DIR/docker-compose.yml" || { echo "❌ 无法下载 CliRelay docker-compose.yml"; return 1; }
  local pgpass
  pgpass=$(openssl rand -hex 16)
  {
    printf 'CLIRELAY_PROJECT_DIR=%s\n' "$CLIRELAY_DIR"
    printf 'AUTH_PATH=/root/.cli-proxy-api\n'
    printf 'CLIRELAY_POSTGRES_DB=cliproxy\n'
    printf 'CLIRELAY_POSTGRES_USER=cliproxy\n'
    printf 'CLIRELAY_POSTGRES_PASSWORD=%s\n' "$pgpass"
  } > "$CLIRELAY_DIR/.env"
  chmod 600 "$CLIRELAY_DIR/.env"
  cp -a "$CLIRELAY_DIR/.env" "$CLIRELAY_DIR/.env.generated"
  echo "✅ CliRelay 部署目录就绪: $CLIRELAY_DIR"
}

# ---------- CliRelay 数据恢复：Dropbox 归档优先，无效则 bootstrap 迁移（旧逻辑原样移植） ----------
restore_clirelay_data() {
  rm -rf "$CLIRELAY_DIR"
  local restored=0
  # 交接继任轮优先消费 rsync 直传的当前生效后端快照。
  if fetch_via_prefetch CliRelay "$CLIRELAY_TAR"; then
    echo "⚡ CliRelay.tar.gz 来自 rsync 直传，跳过 Dropbox"
    if [ -s "$CLIRELAY_TAR" ] && tar -tzf "$CLIRELAY_TAR" >/dev/null 2>&1; then
      rm -rf /tmp/clirelay-restore
      mkdir -p /tmp/clirelay-restore
      tar -xzf "$CLIRELAY_TAR" -C /tmp/clirelay-restore
      if [ -f /tmp/clirelay-restore/docker-compose.yml ] && [ -f /tmp/clirelay-restore/.env ]; then
        mkdir -p "$CLIRELAY_DIR"
        cp -a /tmp/clirelay-restore/. "$CLIRELAY_DIR/"
        mkdir -p "$CLIRELAY_DIR"/auths "$CLIRELAY_DIR"/sql "$CLIRELAY_DIR"/postgres-data "$CLIRELAY_DIR"/redis-data "$CLIRELAY_DIR"/logs "$CLIRELAY_DIR"/data
        echo "✅ Restored CliRelay deployment from rsync fast path"
        restored=1
      fi
    fi
    [ "$restored" = 1 ] || echo "⚠️ rsync CliRelay 快照校验失败，回落 Dropbox"
  fi
  if [ "$restored" != 1 ] && rclone ls "$CLIRELAY_ARCHIVE" > /dev/null 2>&1; then
    echo "📦 Found CliRelay.tar.gz! Downloading and validating..."
    require_free_kb /tmp $((2 * 1024 * 1024)) "clirelay restore preflight"
    if rclone copyto "$CLIRELAY_ARCHIVE" "$CLIRELAY_TAR"; then
      if [ -s "$CLIRELAY_TAR" ] && tar -tzf "$CLIRELAY_TAR" >/dev/null 2>&1; then
        rm -rf /tmp/clirelay-restore
        mkdir -p /tmp/clirelay-restore
        tar -xzf "$CLIRELAY_TAR" -C /tmp/clirelay-restore
        if [ -f /tmp/clirelay-restore/docker-compose.yml ] && [ -f /tmp/clirelay-restore/.env ]; then
          mkdir -p "$CLIRELAY_DIR"
          cp -a /tmp/clirelay-restore/. "$CLIRELAY_DIR/"
          mkdir -p "$CLIRELAY_DIR"/auths "$CLIRELAY_DIR"/sql "$CLIRELAY_DIR"/postgres-data "$CLIRELAY_DIR"/redis-data "$CLIRELAY_DIR"/logs "$CLIRELAY_DIR"/data
          echo "✅ Restored CliRelay deployment from archive"
          restored=1
        else
          echo "⚠️ CliRelay.tar.gz 缺少 docker-compose.yml/.env，转 bootstrap 迁移。"
        fi
      else
        echo "⚠️ CliRelay.tar.gz validation failed, 转 bootstrap 迁移。"
      fi
    else
      echo "⚠️ CliRelay.tar.gz 下载失败，转 bootstrap 迁移。"
    fi
  else
    [ "$restored" = 1 ] || echo "ℹ️ 未找到 CliRelay 归档，从 CLIProxyAPI 数据 bootstrap 迁移。"
  fi
  rm -f "$CLIRELAY_TAR"
  cleanup_archive_workdir
  if [ "$restored" != 1 ]; then
    restore_cliproxyapi_data
    bootstrap_clirelay_from_cliproxyapi
  fi
}

# ---------- CliRelay 全栈启动：postgres 先行 → SQL 导入 → 全栈 up（旧逻辑移植 + 统一端口） ----------
start_clirelay() {
  echo "🚀 Starting CliRelay compose stack..."
  # 2026-12-04（主人）：固定容器名写进 base compose，不只放 override ——
  # updater 或手工 `docker compose` 只读 base 文件，不写就会退回 clirelay-postgres-1 /
  # clirelay-redis-1（面板「db 上报过时」复发路径）。此处幂等注入，下面 override 同值保留。
  python3 - "$CLIRELAY_DIR/docker-compose.yml" <<'PY' || true
import re, sys
path = sys.argv[1]
lines = open(path, encoding="utf-8").read().splitlines()
def ensure(service, name):
    start = next((i for i, l in enumerate(lines) if l == f"  {service}:"), None)
    if start is None:
        return
    end = next((i for i in range(start + 1, len(lines))
                if re.match(r"^  [A-Za-z0-9_.-]+:\s*$", lines[i])), len(lines))
    if not any(l.strip() == f"container_name: {name}" for l in lines[start+1:end]):
        lines.insert(start + 1, f"    container_name: {name}")
ensure("postgres", "clirelay-postgres")
ensure("redis", "clirelay-redis")
open(path, "w", encoding="utf-8").write("\n".join(lines) + "\n")
PY
  [ -f "$CLIRELAY_DIR/.env.generated" ] || cp -a "$CLIRELAY_DIR/.env" "$CLIRELAY_DIR/.env.generated" 2>/dev/null || true
  docker rm -f cli-proxy-api clirelay 2>/dev/null || true
  # CliRelay 路径若残留上一轮 socat/端口桥接，先拆
  sudo pkill -f 'socat.*TCP-LISTEN:20128' 2>/dev/null || true
  $COMPOSE down --remove-orphans 2>/dev/null || true
  # 统一端口 override：官方 compose 绑 8317:8317（0.0.0.0），覆盖为宿主
  # 127.0.0.1:20128 → 容器 8317。与 OmniRoute 同宿主端口，降级后客户端/隧道零改动；
  # override 独立成文件不碰云端归档恢复来的 compose 原件。
  # 2026-12-04（主人要求）：postgres/redis 固定容器名，去掉 compose 自动加的 -1 后缀。
  # DSN 用服务名 postgres/redis 解析（compose 网络别名），改 container_name 不影响连接；
  # 数据卷按 project+service 命名，也不受影响。
  printf '%s\n' \
    'services:' \
    '  cli-proxy-api:' \
    '    ports: !override' \
    '      - "127.0.0.1:20128:8317"' \
    '      - "127.0.0.1:8085:8085"' \
    '      - "127.0.0.1:1455:1455"' \
    '      - "127.0.0.1:54545:54545"' \
    '      - "127.0.0.1:51121:51121"' \
    '      - "127.0.0.1:11451:11451"' \
    '  postgres:' \
    '    container_name: clirelay-postgres' \
    '  redis:' \
    '    container_name: clirelay-redis' \
    > "$CLIRELAY_DIR/docker-compose.port-override.yml"
  $COMPOSE -f "$CLIRELAY_DIR/docker-compose.yml" -f "$CLIRELAY_DIR/docker-compose.port-override.yml" up -d postgres || return 1
  local pg_ok=0
  for i in $(seq 1 30); do
    if $COMPOSE exec -T postgres sh -c '. /clirelay-deploy/.env; pg_isready -U "$CLIRELAY_POSTGRES_USER" -d "$CLIRELAY_POSTGRES_DB"' >/dev/null 2>&1; then
      pg_ok=1
      break
    fi
    sleep 2
  done
  if [ "$pg_ok" != 1 ]; then
    echo "❌ CliRelay postgres 未在预期时间内就绪"
    return 1
  fi
  # 恢复脚本：先导 SQL 再起全栈（PG 数据卷不入归档，每轮均为全新库，直接导入无冲突）
  shopt -s nullglob
  local sql_files=( "$CLIRELAY_DIR"/sql/*.sql )
  shopt -u nullglob
  if [ "${#sql_files[@]}" -gt 0 ]; then
    local latest_sql
    latest_sql=$(ls -1t "${sql_files[@]}" | head -n 1)
    echo "📥 Importing PostgreSQL snapshot: $latest_sql"
    # 2026-12-07：pg_isready 会在 initdb 的临时实例上提前返回成功，随后 entrypoint
    # 关闭临时实例再起正式实例；此时 psql 会报 "the database system is shutting down"，
    # 把可自愈的启动误判为失败并降级。导入改为单事务 + 对瞬态错误重试：
    # 失败会整体回滚，不会留下半套 schema/数据。
    # 2026-12-02：存量归档的 dump 可能带 ACL（`GRANT ... TO clirelay_hostagent`
    # 等），而全新库没有这些角色，psql -v ON_ERROR_STOP=1 会因第一条 GRANT
    # 整体中止 → start_clirelay 返回 1 → 回退。归档侧已改 --no-owner
    # --no-privileges；这里再对存量包做一次过滤，否则旧包会持续锁死恢复。
    # COPY 数据段原样透传（数据行可能恰好以 GRANT 开头，不能误删），
    # 只过滤 COPY 块之外的 ACL/属主语句。
    local import_log=/tmp/clirelay-sql-import.log
    local import_ok=0
    local attempt
    : > "$import_log"
    for attempt in $(seq 1 6); do
      if awk '
        BEGIN { copy = 0; skipped = 0 }
        copy {
          print
          if ($0 == "\\.") copy = 0
          next
        }
        /^COPY .*FROM stdin/ { copy = 1; print; next }
        /^(GRANT|REVOKE)[[:space:]]/ { skipped++; next }
        /^ALTER[[:space:]].*[[:space:]]OWNER[[:space:]]+TO[[:space:]]/ { skipped++; next }
        /^ALTER[[:space:]]+DEFAULT[[:space:]]+PRIVILEGES[[:space:]]/ { skipped++; next }
        { print }
        END {
          if (skipped > 0) {
            print "ℹ️ 已跳过 " skipped " 条 ACL/属主语句（存量归档兼容；新归档已用 --no-privileges）" > "/dev/stderr"
          }
        }
      ' "$latest_sql" \
        | $COMPOSE exec -T postgres sh -c '. /clirelay-deploy/.env; exec psql -U "$CLIRELAY_POSTGRES_USER" -d "$CLIRELAY_POSTGRES_DB" -v ON_ERROR_STOP=1 --single-transaction' \
          2>&1 | tee "$import_log"; then
        import_ok=1
        break
      fi
      if grep -qiE 'the database system is (shutting down|starting up)|connection to server .* failed|database ".*" does not exist|server closed the connection unexpectedly|could not connect' "$import_log"; then
        echo "⏳ PostgreSQL 尚未稳定（第 ${attempt}/6 次），5s 后重试导入..."
        sleep 5
        continue
      fi
      break
    done
    if [ "$import_ok" != 1 ]; then
      echo "❌ PostgreSQL 快照导入失败（详见上方 psql 输出）"
      return 1
    fi
    echo "✅ PostgreSQL 数据导入完成"
  fi
  $COMPOSE -f "$CLIRELAY_DIR/docker-compose.yml" -f "$CLIRELAY_DIR/docker-compose.port-override.yml" up -d || return 1
  # updater（clirelay-updater）只按 CLIRELAY_PROJECT_DIR 找 docker-compose.yml；
  # 该目录是持久数据目录（dsh/clirelay-restore），本身没有 compose → 自动更新会失败。
  # 把 base + 端口/固定名 override 合并后的最终配置写过去（0600），让 updater
  # 重建服务时端口、容器名、数据路径与应用完全一致。
  local _upd_dir
  _upd_dir="$(sed -n 's/^CLIRELAY_PROJECT_DIR=//p' "$CLIRELAY_DIR/.env" | tail -n 1)"
  if [ -n "$_upd_dir" ] && [ -d "$_upd_dir" ]; then
    $COMPOSE -f "$CLIRELAY_DIR/docker-compose.yml" -f "$CLIRELAY_DIR/docker-compose.port-override.yml" config \
      > "$_upd_dir/docker-compose.yml.tmp" 2>/dev/null \
      && mv "$_upd_dir/docker-compose.yml.tmp" "$_upd_dir/docker-compose.yml" \
      && chmod 600 "$_upd_dir/docker-compose.yml"
    echo "🧩 CliRelay updater compose 已生成: $_upd_dir/docker-compose.yml"
  fi
  # CliRelay 全栈起来后再确保 hostagent（面板「主机/数据库」上报）。
  # setup-env 在启动前调用会因 PG 未运行而 SKIP（2026-12-04 实测：10:44 环境
  # 重建时 PG 尚未起，直到手工补跑才恢复），所以收口放在这里，失败不阻塞启动。
  local _ha_script="$HOME/.openclaw/workspace/scripts/clirelay-hostagent-ensure.sh"
  [ -f "$_ha_script" ] || _ha_script="/dropbox/self-hosted/clirelay-hostagent/clirelay-hostagent-ensure.sh"
  if [ -f "$_ha_script" ]; then
    bash "$_ha_script" >/tmp/clirelay-hostagent-ensure.log 2>&1 || true
    echo "🩺 clirelay-hostagent ensure: $(tail -n 1 /tmp/clirelay-hostagent-ensure.log 2>/dev/null || echo 'no output')"
  fi
}

# ---------- CLIProxyAPI 单容器启动（回退后端；端口改绑 20128→容器 8317） ----------
start_cliproxyapi() {
  echo "🚀 Starting CLIProxyAPI container (fallback backend)..."
  docker rm -f cliproxyapi cli-proxy-api clirelay 2>/dev/null || true
  # CliRelay 路径残留的 socat 会抢 20128，先拆
  sudo pkill -f 'socat.*TCP-LISTEN:20128' 2>/dev/null || true
  mkdir -p /tmp/local_CLIPProxyAPI/auth-dir /tmp/local_CLIPProxyAPI/logs /tmp/local_CLIPProxyAPI/plugins
  touch /tmp/local_CLIPProxyAPI/config.yaml
  touch /tmp/local_CLIPProxyAPI/stats.json
  # ① 容器原生即 8317，宿主侧直接绑 20128（与 OmniRoute 同端口，客户端/隧道零改动）
  # ② 官方 compose 的 clirelay-init 会写 config，这里数据是归档/旧目录恢复的，直接挂
  # ③ plugins 目录由 CLIProxyAPI 归档恢复到 /tmp/local_CLIPProxyAPI/plugins；OMC 如存在，
  #    容器还须加入同一 Docker 网络，才能按容器名访问管理 API。
  local -a _cpa_net_args=()
  if docker network inspect oh-my-cpa-standalone >/dev/null 2>&1; then
    _cpa_net_args=(--network oh-my-cpa-standalone)
  fi
  docker run -d \
    --name cliproxyapi \
    --restart unless-stopped \
    -p 127.0.0.1:20128:8317 \
    -e TZ=Asia/Shanghai \
    --add-host=host.docker.internal:host-gateway \
    "${_cpa_net_args[@]}" \
    -v /tmp/local_CLIPProxyAPI/config.yaml:/CLIProxyAPI/config.yaml \
    -v /tmp/local_CLIPProxyAPI/auth-dir:/root/.cli-proxy-api \
    -v /tmp/local_CLIPProxyAPI/logs:/CLIProxyAPI/logs \
    -v /tmp/local_CLIPProxyAPI/stats.json:/CLIProxyAPI/stats.json \
    -v /tmp/local_CLIPProxyAPI/plugins:/CLIProxyAPI/plugins \
    eceasy/cli-proxy-api:latest || return 1
}


# ── 2026-11-26：token 估算器热补丁（防事件循环冻结）──
# 镜像 3.8.54 估算器对整个请求体 JSON 做 CJK 正则全量扫描；
# SSE transform 对每个 chunk 在同一对象上重跑。大上下文请求曾把
# 事件循环冻 5s~265s（11-25 热补丁在 11-26 容器重建时丢失）。
# 重放幂等：已补丁则跳过；上游重构导致形状不符则安全跳过，不阻断部署。

_est_patch_script="${GITHUB_WORKSPACE:-}/.github/scripts/openclaw/patch_omniroute_estimator.py"
patch_omniroute_estimator() {
  local c=omniroute f b tmp changed=0
  if ! docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$c"; then
    echo "[estpatch] omniroute 容器未运行，跳过"
    return 0
  fi
  if [ ! -f "$_est_patch_script" ]; then
    echo "[estpatch] 补丁器缺失，跳过（卡顿风险回归）"
    return 0
  fi
  tmp=$(mktemp -d)
  for f in $(docker exec "$c" sh -c 'grep -rlo "request_body_heuristic" /app/.build/next/server/chunks 2>/dev/null' | sort -u); do
    b=$(basename "$f")
    # 同 evpatch：排除上一轮回写留下的 *.orig-estpatch 备份，避免重复补丁。
    case "$b" in *.orig-*) continue ;; esac
    docker cp "$c:$f" "$tmp/$b.orig" >/dev/null 2>&1 || { echo "[estpatch] 拷出 $b 失败"; continue; }
    if python3 "$_est_patch_script" "$tmp/$b.orig" "$tmp/$b" && [ -s "$tmp/$b" ]; then
      if docker exec -i "$c" node --input-type=module --check < "$tmp/$b" >/dev/null 2>&1; then
        docker exec "$c" sh -c "cp -a $f $f.orig-estpatch" >/dev/null 2>&1 || true
        docker cp "$tmp/$b" "$c:$f" >/dev/null 2>&1 || { echo "[estpatch] 安装 $b 失败"; continue; }
        echo "[estpatch] $b 已补丁"
        changed=1
      else
        echo "[estpatch] $b 语法校验失败，保持原文件"
      fi
    else
      echo "[estpatch] $b 打补丁失败或无需补丁（上游已修复/形状变化），已跳过"
    fi
  done
  rm -rf "$tmp"
  if [ "$changed" -eq 1 ]; then
    docker restart "$c" >/dev/null 2>&1 || { echo "[estpatch] 重启失败，补丁下次重启生效"; return 0; }
    echo "[estpatch] omniroute 已重启使补丁生效"
  fi
  return 0
}


# ── 2026-12-02：usage_evidence 流式泄漏热补丁 ──
# 官方 3.8.54 的 SSE 字段裁剪清单缺 usage_evidence/source/method，导致这两个
# 字段被拼进 content 缓冲（上游 issue #20728，3.8.55 修复）。12-01 曾用本地
# 自建镜像打补丁，但临时 runner 不保留本地镜像、且恢复归档时 tag 会被归一化，
# 结果整条 OmniRoute 启动失败并降级。改回与 estpatch 同款：在运行中的容器里
# 改 chunk → 语法校验 → 回写 → 重启，每轮幂等重放，不依赖任何本地镜像。
_ev_patch_script="${GITHUB_WORKSPACE:-}/.github/scripts/openclaw/patch_omniroute_usage_evidence.py"
_ev_anchor='"service_tier","usage","prompt_tokens"'
_ev_marker='"service_tier","usage","usage_evidence","source","method","prompt_tokens"'
patch_omniroute_usage_evidence() {
  local c=omniroute f b tmp changed=0
  if ! docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$c"; then
    echo "[evpatch] omniroute 容器未运行，跳过"
    return 0
  fi
  if [ ! -f "$_ev_patch_script" ]; then
    echo "[evpatch] 补丁器缺失，跳过（usage_evidence 泄漏风险回归）"
    return 0
  fi
  tmp=$(mktemp -d)
  for f in $(docker exec "$c" sh -c 'grep -rl -- "$1" /app/.build/next/server/chunks 2>/dev/null' sh "$_ev_anchor" | sort -u); do
    b=$(basename "$f")
    # 回写前会留 *.orig-evpatch 备份；它们同样命中锚点，必须排除，
    # 否则重放时会把备份也再补一遍（备份的备份）。
    case "$b" in *.orig-*) continue ;; esac
    if docker exec "$c" sh -c 'grep -q -- "$1" "$2"' sh "$_ev_marker" "$f" >/dev/null 2>&1; then
      echo "[evpatch] $b 已补丁，跳过"
      continue
    fi
    docker cp "$c:$f" "$tmp/$b.orig" >/dev/null 2>&1 || { echo "[evpatch] 拷出 $b 失败"; continue; }
    if python3 "$_ev_patch_script" "$tmp/$b.orig" "$tmp/$b" && [ -s "$tmp/$b" ]; then
      if docker exec -i "$c" node --input-type=module --check < "$tmp/$b" >/dev/null 2>&1; then
        docker exec "$c" sh -c "cp -a $f $f.orig-evpatch" >/dev/null 2>&1 || true
        docker cp "$tmp/$b" "$c:$f" >/dev/null 2>&1 || { echo "[evpatch] 安装 $b 失败"; continue; }
        echo "[evpatch] $b 已补丁"
        changed=1
      else
        echo "[evpatch] $b 语法校验失败，保持原文件"
      fi
    else
      echo "[evpatch] $b 打补丁失败或无需补丁（上游已修复/形状变化），已跳过；不影响启动"
    fi
  done
  rm -rf "$tmp"
  if [ "$changed" -eq 1 ]; then
    docker restart "$c" >/dev/null 2>&1 || { echo "[evpatch] 重启失败，补丁下次重启生效"; return 0; }
    echo "[evpatch] omniroute 已重启使补丁生效"
  fi
  return 0
}


# ---------- 启动：恢复路径走 compose（卷已由 compose 声明复用），bootstrap 路径走 docker run ----------

# 2026-12-07：卷装载（ai-fetch 解 2.9G tar，实测约 80s）与容器启动必须互斥。
# 事故形态：容器先在空卷上启动并打开 storage.sqlite，随后 tar 替换卷内文件，
# 进程一直持有已 unlink 的旧 inode → 面板/API 看到 0 渠道、0 key，/healthz 仍 200。
# 锁文件与 .github/scripts/handoff/ai-payload-fetch.sh 共用。
_OMNIROUTE_VOLUME_LOCK=/tmp/omniroute-volume.lock

_start_omniroute_body() {
  # 2026-12-02：镜像口径先于一切启动动作收敛（详见 normalize_omniroute_image 注释）。
  normalize_omniroute_image
  docker rm -f omniroute 2>/dev/null || true
  docker volume create "$OMNIROUTE_VOLUME" >/dev/null
  if [ -f "$OMNIROUTE_DIR/docker-compose.yml" ]; then
    # 2026-11-07（主人拍板）：每次部署都拉 :latest 的当下最新镜像。
    # 单独 pull 而非 up --pull always：pull 失败只告警、不阻断 up（沿用本地
    # 缓存镜像），避免 Docker Hub 抖动把整条网关降级链打挂。
    docker compose -p omniroute -f "$OMNIROUTE_DIR/docker-compose.yml" \
      --project-directory "$OMNIROUTE_DIR" pull omniroute \
      || echo "⚠️ OmniRoute :latest 拉取失败，沿用本地缓存镜像（不阻断启动）"
    docker compose -p omniroute -f "$OMNIROUTE_DIR/docker-compose.yml" \
      --project-directory "$OMNIROUTE_DIR" up -d || return 1
  else
    # bootstrap 路径同样要带长上下文阈值 —— 与上方 compose heredoc
    # （restore 路径）保持同值，否则归档缺失的冷启动会被默认
    # readiness 80s + provider 失败计数 7/15 又快快打成熔断。
    # 阈值依据见 compose heredoc 处的注释块（2026-10-12 实测调参）。
    # 2026-11-07（主人拍板）：冷启动同样先刷新 :latest，本地有旧缓存也不会用旧版。
    docker image pull "$OMNIROUTE_IMAGE" \
      || echo "⚠️ OmniRoute :latest 拉取失败，沿用本地缓存镜像（不阻断启动）"
    docker run -d \
      --name omniroute \
      --restart unless-stopped \
      --stop-timeout 40 \
      --cpu-shares 4096 \
      -p 127.0.0.1:20128:20128 \
      -e PORT=20128 \
      -e OMNIROUTE_MEMORY_MB=4096 \
      -e BASE_URL=http://omniroute:20128 \
      -e AUTH_COOKIE_SECURE=true \
      -e PRICING_SYNC_ENABLED=true \
      -e REQUEST_TIMEOUT_MS=1800000 \
      -e OMNIROUTE_DIRECT_HEADERS_TIMEOUT_MS=150000 \
      -e OMNIROUTE_DIRECT_RESPONSE_RETRY_TIMEOUT_MS=600000 \
      -e STREAM_READINESS_TIMEOUT_MS=600000 \
      -e STREAM_READINESS_MAX_TIMEOUT_MS=900000 \
      -e OMNIROUTE_AGENT_GOAL_READINESS_MAX_TIMEOUT_MS=900000 \
      -e STREAM_ACTIVE_TIMEOUT_MS=1800000 \
      -e FETCH_TIMEOUT_MS=1800000 \
      -e STREAM_IDLE_TIMEOUT_MS=1800000 \
      -e OMNIROUTE_CIRCUIT_BREAKER_API_KEY_THRESHOLD=30 \
      -e OMNIROUTE_CIRCUIT_BREAKER_API_KEY_RESET_MS=60000 \
      -e OMNIROUTE_PROVIDER_BREAKER_API_KEY_FAILURE_THRESHOLD=60 \
      -e OMNIROUTE_PROVIDER_BREAKER_API_KEY_DEGRADATION_THRESHOLD=20 \
      -e OMNIROUTE_PROVIDER_BREAKER_API_KEY_COOLDOWN_MS=180000 \
      -e OMNIROUTE_PROVIDER_BREAKER_API_KEY_MAX_BACKOFF_MULTIPLIER=2 \
      --add-host host.docker.internal:host-gateway \
      -v "$OMNIROUTE_VOLUME:/app/data" \
      --env-file "$OMNIROUTE_DIR/.env" \
      "$OMNIROUTE_IMAGE" || return 1
  fi
  patch_omniroute_estimator
  patch_omniroute_usage_evidence
}

start_omniroute() {
  echo "🚀 Starting OmniRoute container..."
  # 2026-12-07：先拿卷锁。ai-fetch 正在解包时在这里等它装完，避免在空卷上启动；
  # 若 300s 内拿不到锁，宁可让本次启动失败走降级链，也不启动一个空库实例。
  (
    flock -x -w 300 9 || exit 75
    _start_omniroute_body
  ) 9>"$_OMNIROUTE_VOLUME_LOCK"
  local _rc=$?
  if [ "$_rc" = 75 ]; then
    echo "❌ 等待 ai-fetch 卷装载锁超时（300s）；为避免在空卷上启动，放弃本次 OmniRoute 启动"
  fi
  return "$_rc"
}

# 2026-11-06（主人拍板）：prestart 后台脚本已完成「归档恢复 + 起容器」时
# 跳过这一整段（数据卷/镜像/compose 均已就位），只保留下方 P5b 等齐门 +
# 健康判定 + 降级链。未预起 / 预起失败 → 走原同步路径，行为与改造前一致。
if [ "${OMNIROUTE_PRESTART:-0}" != "1" ]; then
cleanup_archive_workdir
# 数据准备失败不终止（bootstrap 全新部署兜底，与旧 CliRelay 同口径）
if ! restore_omniroute_data; then
  bootstrap_omniroute
  # P0 加固（2026-10-11）：归档明明存在却没恢复成 = 数据事故信号，必须炸响。
  # 当天事故即此形态：cleanup 误删解包目录 → 恒报"缺少 docker-compose.yml/.env"
  # → 静默 bootstrap 空库上岗，全靠归档脚本 1MB 体积门才没让空库覆盖云端好包。
  if [ "$OMNIROUTE_ARCHIVE_SEEN" = "1" ]; then
    if source "${GITHUB_WORKSPACE}/.github/scripts/telegram/tg_notify.sh" 2>/dev/null; then
      msg=""
      tg_add_title msg "🚨 AI 网关归档恢复失败 · 空库兜底"
      tg_add_kv msg "现象" "Dropbox 归档存在，但本轮恢复未走通，已 bootstrap 空库"
      tg_add_kv msg "影响" "无渠道/无入站 key，客户端 401；1MB 体积门将拦住空库回传"
      tg_add_note msg "根因看本轮日志 AI 网关恢复步骤（下载归档之后）的段落"
      tg_add_footer msg
      send_tg "$msg" alert || true
    fi
  fi
fi
fi

# ---------- 主流程：三后端启动顺序（2026-12-03 简化口径） ----------
# 规则（主人定）：
#   · 默认 auto：从 OmniRoute 开始；
#   · workflow_dispatch 指定 ai_backend=X：从 X 开始，结果随交接沿用；
#   · 交接继任轮用 preferred_backend 带入上一轮生效后端（粘性）；
#   · 无论从谁开始，失败都按固定顺序继续降级，绝不硬失败；
#   · 首个成功者 = ACTIVE_BACKEND，写入状态文件交给下一轮。
REQ_BACKEND="${AI_BACKEND_INPUT:-auto}"
START_BACKEND="$REQ_BACKEND"
if [ -z "$START_BACKEND" ] || [ "$START_BACKEND" = "auto" ]; then
  # 2026-12-04 主人要求：空值/auto 时默认「当前正在使用的网关」，
  # 而不是固定 OmniRoute。优先级：preferred > 持久区 > /tmp 镜像 > omniroute。
  # 2026-12-06 治本：持久区优先——新 VM 的 /tmp 会被重置清空，若只读 /tmp
  # 就会丢掉粘性、回落 OmniRoute（本轮 CliRelay→OmniRoute 事故根因）。
  _prev=""
  [ -f "$BACKEND_STATE_PERSIST" ] && _prev="$(grep -m1 '^ACTIVE_BACKEND=' "$BACKEND_STATE_PERSIST" 2>/dev/null | cut -d= -f2- || true)"
  if [ -z "$_prev" ] && [ -f /tmp/active-ai-backend.env ]; then
    _prev="$(grep -m1 '^ACTIVE_BACKEND=' /tmp/active-ai-backend.env 2>/dev/null | cut -d= -f2- || true)"
  fi
  START_BACKEND="${AI_BACKEND_PREFERRED:-${_prev:-omniroute}}"
fi
case "$START_BACKEND" in
  omniroute|clirelay|cliproxyapi) ;;
  *) START_BACKEND="omniroute" ;;
esac
BACKEND_CHAIN="$START_BACKEND"
for _b in omniroute clirelay cliproxyapi; do
  [ "$_b" = "$START_BACKEND" ] || BACKEND_CHAIN="$BACKEND_CHAIN $_b"
done
echo "🎯 起始后端：${START_BACKEND}；尝试顺序：${BACKEND_CHAIN}"

ACTIVE_BACKEND=""
FALLBACK_REASON=""
for _b in $BACKEND_CHAIN; do
  echo "🚀 尝试后端：${_b}"
  _ok=0
  case "$_b" in
    omniroute)
      { [ "${OMNIROUTE_PRESTART:-0}" = "1" ] || start_omniroute; } \
        && wait_api_ready "omniroute" 150 && _ok=1 || true
      ;;
    clirelay)
      restore_clirelay_data || true
      start_clirelay && wait_clirelay_ready "clirelay" 120 && _ok=1 || true
      ;;
    cliproxyapi)
      restore_cliproxyapi_data
      start_cliproxyapi && wait_clirelay_ready "cliproxyapi" 120 && _ok=1 || true
      ;;
  esac
  if [ "$_ok" = "1" ]; then
    ACTIVE_BACKEND="$_b"
    break
  fi
  [ -z "${FALLBACK_REASON:-}" ] && FALLBACK_REASON="${_b} 未能在预期时间内就绪 · 启动或 20128 健康检查失败"
  case "$_b" in
    omniroute)
      docker logs omniroute --tail 100 2>/dev/null || true
      docker rm -f omniroute 2>/dev/null || true
      ;;
    clirelay)
      $COMPOSE logs --tail 80 2>/dev/null || true
      $COMPOSE down -v --remove-orphans 2>/dev/null || true
      docker rm -f cli-proxy-api clirelay 2>/dev/null || true
      ;;
    cliproxyapi)
      docker logs cliproxyapi --tail 100 2>/dev/null || true
      ;;
  esac
done

if [ -z "${ACTIVE_BACKEND:-}" ]; then
  echo "❌ 三个后端全部未就绪（${BACKEND_CHAIN}）"
  printf 'ACTIVE_BACKEND=none\n' > "$BACKEND_STATE"
  printf 'START_BACKEND=%s\n' "$START_BACKEND" >> "$BACKEND_STATE"
  printf 'FALLBACK_REASON=%s\n' "${FALLBACK_REASON:-全部后端未就绪}" >> "$BACKEND_STATE"
  _ai_m=""; tg_add_title _ai_m "❌ AI 网关全部未就绪"
  tg_add_kv _ai_m "起始" "$START_BACKEND"
  _ai_notify alert
  docker logs cliproxyapi --tail 100 2>/dev/null || true
  exit 1
fi

docker ps -a
if [ "$ACTIVE_BACKEND" = "$START_BACKEND" ]; then
  FALLBACK_REASON=""
  echo "✅ 当前生效 AI 网关: ${ACTIVE_BACKEND}"
else
  echo "✅ 已降级，当前生效 AI 网关: ${ACTIVE_BACKEND}（起始 ${START_BACKEND}）"
fi

{
  printf 'ACTIVE_BACKEND=%s\n' "$ACTIVE_BACKEND"
  printf 'START_BACKEND=%s\n' "$START_BACKEND"
  if [ -n "${FALLBACK_REASON:-}" ]; then printf 'FALLBACK_REASON=%s\n' "$FALLBACK_REASON"; fi
} > "$BACKEND_STATE"
# 2026-12-06 治本：写回持久真源，供下一轮（尤其新 VM 冷启动）继承粘性。
# mkdir -p 兼顾 dropbox 挂载尚未就绪的竞态；写失败不致命（/tmp 镜像仍在）。
if mkdir -p "$(dirname "$BACKEND_STATE_PERSIST")" 2>/dev/null; then
  cp -f "$BACKEND_STATE" "$BACKEND_STATE_PERSIST" 2>/dev/null \
    || echo "⚠️ 后端粘性持久区写入失败（$BACKEND_STATE_PERSIST），本轮以 /tmp 镜像为准"
fi

# ── 就绪/降级 TG 通知（2026-11-01 补齐）：OMNIROUTE_NOTIFY=0 可关（pinned
# 定点验证时免打扰）；降级带回退原因。版式与六网关脚本同款（title+footer）。
# 2026-11-08（主人拍板）：OmniRoute 主用就绪的通知不阻塞部署收口，交给
# notify-omniroute-deferred.sh 后台等首个容器健康结论再发；降级/全败仍立即发。
if [ "${OMNIROUTE_NOTIFY:-1}" != "0" ]; then
  _ai_deferred="${GITHUB_WORKSPACE}/.github/scripts/openclaw/notify-omniroute-deferred.sh"
  if [ "$ACTIVE_BACKEND" = "omniroute" ] && [ -z "${FALLBACK_REASON:-}" ] && [ -f "$_ai_deferred" ]; then
    # starting = healthcheck start_period（120s）保护期正常态，同步通知必然
    # 撞上它，每轮都出「🟡 健康检查未通过」假警报（run 42434537774 实锤）。
    # 后台等待有界（300s 上限，超时按现值仍发），隧道/后续步骤照常先行。
    nohup bash "$_ai_deferred" \
      omniroute "${OMNIROUTE_IMAGE:-diegosouzapw/omniroute:latest}" \
      > /tmp/omniroute-notify.out 2>&1 &
    echo "📨 [notify] OmniRoute 就绪通知已后台化（pid $!）：等容器健康结论再发，不阻塞收口"
  else
    # 延后脚本缺失（半包 checkout 等）→ 回落同步定性，绝不静默丢通知
    _ai_m=""
    # 自检先行：容器健康状态决定标题图标（规范 · 状态图标语义）——
    # 2026-11-06 04:16 实拍「容器 starting」仍报 🟢「已就绪」，图标与结论矛盾。
    _ai_hc="$(curl -s --connect-timeout 2 -o /dev/null -w '%{http_code}' http://127.0.0.1:20128/healthz 2>/dev/null || true)"
    case "$ACTIVE_BACKEND" in
      omniroute)   _ai_ct="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' omniroute 2>/dev/null || true)" ;;
      # CliRelay 与 CLIProxyAPI 的主容器都叫 cli-proxy-api（compose 固定名），
      # 旧写法 `clirelay` 在本轮改名后已不存在，会永远取空 → 健康状态当 none。
      clirelay|cliproxyapi) _ai_ct="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' cli-proxy-api 2>/dev/null || true)" ;;
    esac
    _ai_ct_bad=0
    case "${_ai_ct:-none}" in
      ""|none|healthy) ;;
      *) _ai_ct_bad=1 ;;
    esac
    # 2026-11-18 档位收紧（规范 · 档位判定）：⚠️ 降级回退 = 主用后端没起来 → alert；
    # 🟡 等即可 / 🟢 就绪 = 常态运行信号 → 普通档。
    if [ -n "${FALLBACK_REASON:-}" ]; then
      tg_add_title _ai_m "⚠️ AI 网关已降级 · ${ACTIVE_BACKEND}"
      tg_add_kv _ai_m "回退原因" "${FALLBACK_REASON}"
      _ai_tier="alert"
    elif [ "$_ai_ct_bad" = "1" ]; then
      # 🟡 = 降级但服务在（等即可），不与 🟢 混用（规范 · 状态图标语义）
      tg_add_title _ai_m "🟡 AI 网关已就绪 · ${ACTIVE_BACKEND}"
      tg_add_kv _ai_m "结论" "服务已监听，容器健康检查未通过（${_ai_ct}），等即可"
      _ai_tier=""
    else
      tg_add_title _ai_m "🟢 AI 网关已就绪 · ${ACTIVE_BACKEND}"
      tg_add_kv _ai_m "结论" "服务已就绪，健康检查通过"
      _ai_tier=""
    fi
    # 2026-12-03：把「从谁开始、现在是谁」讲清楚，一眼看出是否发生降级
    tg_add_kv _ai_m "起始" "${START_BACKEND:-omniroute}"
    # 2026-11-01 首弹实拍（run 41351683271，主人转发反馈）：原版只有标题+footer，
    # 比五网关就绪通知薄 —— 补齐 接口/镜像（omniroute）/自检 三件。统一端口方案：
    # 三后端全部服务在 127.0.0.1:20128（降级不换端口），接口行恒同。OmniRoute 是
    # token 口径无签到，无资产段（assets CLI 无此源）。
    tg_add_path _ai_m "接口" "http://127.0.0.1:20128/v1"
    if [ "$ACTIVE_BACKEND" = "omniroute" ]; then
      tg_add_path _ai_m "镜像" "${OMNIROUTE_IMAGE:-未知}"
    fi
    # 自检是两个机器值（端口+HTTP 码、容器状态）→ 手拼 <code>（规范 · 取值行口径）
    _ai_hc_txt="<code>20128 HTTP $(escape_html "${_ai_hc:-000}")</code>"
    if [ -n "${_ai_ct:-}" ]; then
      _ai_hc_txt="${_ai_hc_txt} · 容器 <code>$(escape_html "$_ai_ct")</code>"
    fi
    tg_add_block _ai_m "自检：${_ai_hc_txt}"
    _ai_notify "${_ai_tier:-}"
  fi
fi

# Hand off to the systemd unit (Restart=always) instead of a bare
# nohup, so the tunnel survives signal sweeps and restarts itself.
if [ -f "$GITHUB_WORKSPACE/.github/scripts/tunnels/tunnels.sh" ]; then
  bash "$GITHUB_WORKSPACE/.github/scripts/tunnels/tunnels.sh" ensure ai-api || true
else
  nohup cloudflared tunnel run --protocol http2 --url http://127.0.0.1:20128 ai-api \
    > ~/.openclaw/logs/cloudflared_omniroute.log 2>&1 &
  sleep 5
  echo $! > ~/.openclaw/logs/cloudflared_omniroute.pid
fi

echo "ai-api 命名隧道已启动（systemd 托管，固定地址模式），当前后端: ${ACTIVE_BACKEND}"

# ── oh-my-cpa 自愈（2026-12-12）：CPA 后端时拉起管理面板 + 公网隧道 ──
# 背景：23:09 环境重建时 OMC 不在任何拉起清单里，容器/卷丢失后无人恢复，
# board 用量随之断供。本段幂等：配置目录在才拉，容器在跑则跳过；
# 数据卷优先从 Dropbox 归档恢复（omc-data.tar.gz），无归档才空卷起。
if [ "$ACTIVE_BACKEND" = "cliproxyapi" ] && [ -f "$HOME/.openclaw/ai-gateway/oh-my-cpa/compose.yml" ]; then
  _omc_dir="$HOME/.openclaw/ai-gateway/oh-my-cpa"
  if ! docker ps --format '{{.Names}}' 2>/dev/null | grep -qx 'oh-my-cpa'; then
    echo "🔄 oh-my-cpa 未运行，尝试自愈拉起…"
    rclone copyto dropbox:self-hosted/ai-gateway/omc-data.tar.gz /tmp/omc-data.tar.gz >/dev/null 2>&1 || true
    if [ -s /tmp/omc-data.tar.gz ]; then
      _vol=$(docker volume ls -q -f name='oh-my-cpa_oh-my-cpa-data' | head -1)
      if [ -z "$_vol" ]; then docker volume create oh-my-cpa_oh-my-cpa-data >/dev/null; fi
      _mp=$(docker volume inspect oh-my-cpa_oh-my-cpa-data --format '{{.Mountpoint}}' 2>/dev/null || true)
      # 有主库则不覆盖（卷里已有数据时优先用卷内数据，2026-12-13 补）
      if [ -n "$_mp" ] && [ -d "$_mp" ] && [ ! -f "$_mp/oh-my-cpa.db" ]; then
        sudo tar xzf /tmp/omc-data.tar.gz -C "$_mp" 2>/dev/null || true
        echo "✅ oh-my-cpa 数据卷已从 Dropbox 恢复"
      elif [ -n "$_mp" ] && [ -d "$_mp" ] && [ -f "$_mp/oh-my-cpa.db" ]; then
        # 有主库但页面偏好可能为空（实测 2026-12-13：卷在但 ui_preferences 0 行，
        # 面板自定义布局/分组图标全丢）。不覆盖整库，只把归档 里缺失的偏好行补齐。
        _omc_tmp=$(mktemp -d /tmp/omc-prefs-patch.XXXXXX)
        if sudo tar xzf /tmp/omc-data.tar.gz -C "$_omc_tmp" 2>/dev/null \
           && [ -f "$_omc_tmp/oh-my-cpa.db" ]; then
          sudo python3 - "$_omc_tmp/oh-my-cpa.db" "$_mp/oh-my-cpa.db" <<'PY' 2>/dev/null || true
import sqlite3, sys
arc, cur = sys.argv[1], sys.argv[2]
s = sqlite3.connect(f"file:{arc}?mode=ro", uri=True)
try:
    rows = s.execute("SELECT pref_key, pref_value, updated_at_ms FROM ui_preferences").fetchall()
except Exception:
    rows = []
c = sqlite3.connect(cur, timeout=30)
c.execute("PRAGMA busy_timeout=10000")
added = 0
for r in rows:
    cur2 = c.execute("INSERT OR IGNORE INTO ui_preferences(pref_key,pref_value,updated_at_ms) VALUES(?,?,?)", r)
    if cur2.rowcount > 0:
        added += 1
c.commit(); c.close(); s.close()
print(added)
PY
          echo "🧩 oh-my-cpa 偏好行已补齐"
        fi
        sudo rm -rf "$_omc_tmp"
      fi
    fi
    (cd "$_omc_dir" && docker compose up -d >/dev/null 2>&1) || true
    # CPA 容器加入 OMC 网络（管理 API 按容器名访问）
    docker network inspect oh-my-cpa-standalone >/dev/null 2>&1 &&       docker network connect oh-my-cpa-standalone cliproxyapi >/dev/null 2>&1 || true
  fi
  # 全库级恢复对账（2026-12-14）：每轮部署都比对 live 与归档整库，
  # 归档更新或 live 读失败 → 停容器整库替换（并入 live 增量事件）→ 重启。
  # 旧逻辑只补 ui_preferences 单表、且读失败（-1）被静默当「非空」跳过，
  # 交接时新机空库最终只剩偏好、events 丢光（2026-12-13 实测）。
  _omc_mp=""
  _omc_mp=$(docker volume inspect oh-my-cpa_oh-my-cpa-data --format '{{.Mountpoint}}' 2>/dev/null || true)
  if [ -n "$_omc_mp" ]; then
    sudo chown -R 10001:10001 "$_omc_mp" 2>/dev/null || true
    rclone copyto dropbox:self-hosted/ai-gateway/omc-data.tar.gz /tmp/omc-data.tar.gz >/dev/null 2>&1 || true
    if [ -s /tmp/omc-data.tar.gz ]; then
      _omc_tmp=$(mktemp -d /tmp/omc-full-reconcile.XXXXXX)
      if sudo tar xzf /tmp/omc-data.tar.gz -C "$_omc_tmp" 2>/dev/null && [ -f "$_omc_tmp/oh-my-cpa.db" ]; then
        _omc_dec=$(sudo python3 - "$_omc_tmp/oh-my-cpa.db" "$_omc_mp/oh-my-cpa.db" <<'PY' 2>/dev/null || echo "error"
import sqlite3, sys
arc_path, live_path = sys.argv[1], sys.argv[2]
def stat(p):
    try:
        c = sqlite3.connect(f"file:{p}?mode=ro", uri=True)
        try:
            n, mx = c.execute("SELECT COUNT(*), COALESCE(MAX(timestamp_ms),0) FROM usage_events").fetchone()
        except Exception:
            n, mx = 0, 0
        pf = 0
        try: pf = c.execute("SELECT COUNT(*) FROM ui_preferences").fetchone()[0]
        except Exception: pass
        c.close(); return n, mx, pf
    except Exception:
        return None
a = stat(arc_path); l = stat(live_path)
if a is None:
    print("noarchive"); sys.exit(0)
an, amx, apf = a
if l is None:
    print("replace readfail"); sys.exit(0)
ln, lmx, lpf = l
lpf = lpf or 0
if amx > lmx or an > ln or (ln == 0 and an > 0) or (lpf == 0 and apf > 0):
    print("replace arc_ev=%d arc_max=%d live_ev=%d live_max=%d" % (an, amx, ln, lmx))
else:
    print("skip arc_ev=%d live_ev=%d" % (an, ln))
PY
)
        case "$_omc_dec" in
          replace*)
            echo "🔄 oh-my-cpa 全库恢复（归档领先于 live）: $_omc_dec"
            docker stop oh-my-cpa >/dev/null 2>&1 || true
            sudo python3 - "$_omc_tmp/oh-my-cpa.db" "$_omc_mp/oh-my-cpa.db" <<'PY' 2>/dev/null || true
import sqlite3, sys
arc, live = sys.argv[1], sys.argv[2]
try:
    c = sqlite3.connect(arc, timeout=30)
    c.execute("PRAGMA busy_timeout=10000")
    c.execute(f"ATTACH DATABASE 'file:{live}?mode=ro' AS liv")
    try:
        cols = [d[1] for d in c.execute("PRAGMA liv.table_info(usage_events)") if d[1] != "id"]
        if cols:
            ph = ",".join("?"*len(cols))
            rows = c.execute(f"SELECT {','.join(cols)} FROM liv.usage_events").fetchall()
            c.executemany(f"INSERT OR IGNORE INTO usage_events({','.join(cols)}) VALUES({ph})", rows)
            c.commit()
    except Exception:
        pass
    c.execute("DETACH liv"); c.close()
except Exception:
    pass
PY
            sudo cp -f "$_omc_tmp/oh-my-cpa.db" "$_omc_mp/oh-my-cpa.db" 2>/dev/null || cp -f "$_omc_tmp/oh-my-cpa.db" "$_omc_mp/oh-my-cpa.db" 2>/dev/null || true
            sudo rm -f "$_omc_mp/oh-my-cpa.db-wal" "$_omc_mp/oh-my-cpa.db-shm" 2>/dev/null || true
            sudo chown -R 10001:10001 "$_omc_mp" 2>/dev/null || true
            docker start oh-my-cpa >/dev/null 2>&1 || (cd "$_omc_dir" && docker compose up -d >/dev/null 2>&1) || true
            echo "✅ oh-my-cpa 全库恢复完成（$_omc_dec）"
            ;;
          skip*)
            echo "ℹ️ oh-my-cpa live 数据不落后于归档，跳过全库恢复（$_omc_dec）"
            ;;
          noarchive*)
            echo "⚠️ oh-my-cpa 归档库不可读，跳过对账"
            ;;
          *)
            echo "⚠️ oh-my-cpa 全库对账判定失败（判定='$_omc_dec'），数据完整性待人工确认"
            ;;
        esac
      else
        echo "⚠️ oh-my-cpa 归档包解压失败，跳过全库对账"
      fi
      sudo rm -rf "$_omc_tmp" /tmp/omc-data.tar.gz 2>/dev/null || true
    else
      echo "⚠️ oh-my-cpa 归档包不可用（拉取失败），跳过全库对账"
    fi
  fi
  # token 自愈（2026-12-12 补）：凭据文件在重建时会丢（fee1d7dd 实测），
  # 缺失时用已登录的 cert 现取 token 写回 0600 环境文件，unit 按 token 模式跑。
  _omc_secret="$HOME/.openclaw/.secrets/cloudflare-omc.env"
  if [ ! -s "$_omc_secret" ]; then
    mkdir -p "$(dirname "$_omc_secret")"
    _tok=$(cloudflared tunnel token ai-api-omc 2>/dev/null || true)
    if [ -n "$_tok" ]; then
      (umask 077; printf 'CLOUDFLARE_AI_API_OMC_TOKEN=%s\n' "$_tok" > "$_omc_secret")
      echo "🔑 oh-my-cpa 隧道 token 已补齐（0600）"
    fi
  fi
  if [ -f "$GITHUB_WORKSPACE/.github/scripts/tunnels/tunnels.sh" ]; then
    bash "$GITHUB_WORKSPACE/.github/scripts/tunnels/tunnels.sh" ensure ai-api-omc || true
  fi
fi

