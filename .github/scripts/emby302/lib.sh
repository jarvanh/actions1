#!/bin/bash
# emby302 公共 shell 函数库
#
# 被 emby.yml 的多个步骤 source 复用（install emby / backup emby data / 收尾归档）。
# 只定义函数、不设 shell 选项，避免污染调用方的 `set -euo pipefail` 语义。
#
# 用法：
#   source "$GITHUB_WORKSPACE/.github/scripts/emby302/lib.sh"
#
# 注意：本文件不做 `set -e`，被调用方决定错误处理策略；函数内部一律显式判断返回值。

# ---------- 磁盘空间预检 ----------
# 备份/恢复历史上涉及 30GB 级 tarball（现主链路已改流式、不落本地盘，见 emby.yml；
# 本预检对兜底/历史路径仍有效），落盘前先确认空间，避免解压到一半才失败、
# 留下半恢复的残库（残库会被 Emby 当成空库重建，风险极高）。
free_kb() {
  df -Pk "${1:-/tmp}" | awk 'NR==2 {print $4}'
}

require_free_kb() { # $1=路径 $2=需要的 KB $3=场景名
  local path="$1" min_kb="$2" label="$3"
  local avail
  avail=$(free_kb "$path")
  if [ "${avail:-0}" -lt "$min_kb" ]; then
    echo "❌ ${label}: insufficient free space at ${path}. available=${avail}KB required=${min_kb}KB" >&2
    return 1
  fi
  echo "✅ ${label}: free space ok at ${path}. available=${avail}KB required=${min_kb}KB"
}

# ---------- /mnt 容量预算（动态分配） ----------
# /mnt 是共享分区，上面有两个消费者，且它们的大小都只有运行时才知道：
#   /mnt/emby-cache   —— emby 图片缓存（由 /var/lib/emby/cache 软链过来），解压后才有答案
#   /mnt/vfs/onedrive —— rclone VFS 缓存，随播放/扫描增长
# 所以不写死"缓存约 30GB"这类历史经验值，一律按实时剩余空间分配：
#   预留 MNT_RESERVE_KB 给 emby-cache 增长与安全垫，其余基本全给 VFS；
#   运行期若真被挤到，由 --vfs-cache-min-free-space 主动逐出让位。
MNT_RESERVE_KB=${MNT_RESERVE_KB:-$((6 * 1024 * 1024))}   # 6GB，可用 workflow env 覆盖

mnt_total_kb() { df -Pk /mnt | awk 'NR==2 {print $2}'; }
mnt_free_kb()  { df -Pk /mnt | awk 'NR==2 {print $4}'; }
dir_used_kb() {                                 # 目录实际占用；不存在或无权限算 0
  local u
  u=$(sudo du -sk "$1" 2>/dev/null | awk '{print $1}')
  echo "${u:-0}"
}

# 可分配余量 = 当前空闲 - 预留
# （VFS 与 emby-cache 的占用已经体现在 free 里，此处不重复扣减）
mnt_headroom_kb() {
  local h
  h=$(( $(mnt_free_kb) - MNT_RESERVE_KB ))
  [ "$h" -gt 0 ] || h=0
  echo "$h"
}

# VFS 缓存上限：余量基本全部给它（剩余空间都可以拿去用），仅保留 2GB 下限防止退化
alloc_vfs_cache_kb() {
  local min_kb=$((2 * 1024 * 1024)) h
  h=$(mnt_headroom_kb)
  if [ "$h" -lt "$min_kb" ]; then echo "$min_kb"; else echo "$h"; fi
}

# ---------- 归档临时文件清理 ----------
# 清理备份 tarball（当前主链路已改流式、不落本地盘，见 emby.yml；此清理针对
# 兜底/历史路径的遗留产物）——体积巨大，成功失败都要清掉，否则占满根分区。
cleanup_archive_workdir() {
  sudo rm -f "$HOME/emby-backup.tar.zst" /tmp/emby-backup.tar.zst 2>/dev/null || true
}

# ---------- Emby 数据完整性校验 ----------
# 真正的校验逻辑在 emby_guard.py 里（两处共用同一份实现，避免走样）。
# 不通过即以非零码返回，调用方必须据此中止，绝不能带着残库继续。
validate_emby_data() { # $1=emby 数据根目录
  local root="$1"
  sudo test -f "$root/data/users.db" || return 1
  sudo test -f "$root/data/library.db" || return 1
  # sudo 默认不透传环境变量，所以在这里显式把 EMBY_USER 带进去
  # （用户名来自 workflow secret，不能写死在脚本里）
  sudo EMBY_USER="${EMBY_USER:-}" python3 "$EMBY302_DIR/emby_guard.py" "$root"
}

# ---------- 日志归档脱敏 ----------
# 用于把 runner 上的日志 tail 进 workflow 归档（仓库公开，必须拦一道）：
#   redact_log  —— ge2o 等第三方日志：整行丢弃噪声 + 脱敏密钥与 URL
#   redact_urls —— odlink 等自有日志：本身已脱敏，这里只再拦一道 URL
# 注意：探活诊断另有一套更严格的脱敏（连媒体路径一起脱），在 emby.yml 内就地定义，
# 因为它要脱的东西更多，不应与这里的归档口径混用。
redact_log() {
  grep -v "headers to encode cacheKey" \
    | sed -E 's/api_key=[^& ]*/api_key=[redacted]/g; s/X-Emby-Token=[^& ]*/X-Emby-Token=[redacted]/g; s#https?://[^ "]*#<url>#g'
}

redact_urls() {
  sed -E 's#https?://[^ "]*#<url>#g'
}

# ge2o.log 归档：取最近 N 行**真实客户端请求**，而不是纯 tail。
# 为什么不能纯 tail：watchdog 每分钟对服务做一次自探针（来源 127.0.0.1），
# 一轮下来上千行，纯 tail -n 60/80 拿到的一屏全是探针噪声，真正的播放/取链
# 请求一行都看不到（odlink.log 已按同样思路改过，ge2o.log 之前漏了）。
# 先按耗时列挑出请求行、再排掉本机探针；若本轮确实没有客户端访问（全被排空）
# 只报一行计数，不回退纯 tail（否则归档全是自探针噪声、可观测性反而更差）。
ge2o_archive() { # $1=保留行数（默认 60）
  local n="${1:-60}" body probes
  body=$(grep -aE '\| [0-9.]+(µs|ms|s) \|' /opt/logs/ge2o.log 2>/dev/null \
         | grep -av '127\.0\.0\.1' | tail -n "$n" || true)
  if [ -n "$body" ]; then
    printf '%s\n' "$body" | redact_log
    return 0
  fi
  # 排空 = 本轮没有客户端请求（夜里无人播放是常态）。此时**不能**回退纯 tail：
  # 吐出来的全是自探针，等于把问题原样保留。只报一行计数即可。
  [ -s /opt/logs/ge2o.log ] || { echo "(无 ge2o.log)"; return 0; }
  probes=$(grep -ac '127\.0\.0\.1' /opt/logs/ge2o.log 2>/dev/null || echo 0)
  echo "(本轮无客户端请求行；自探针 ${probes} 行已省略)"
}

# ---------- 直链源的"唯一真相" ----------
# host 与 token 由 start odlink 步骤写入这两个文件，ge2o 配置、启动探活、
# 运行中 watchdog 全部从这里读，保证三者打到同一个源——否则会出现
# "探活通过、但 ge2o 实际还在绕 OpenList" 的假健康。
link_host() {
  cat /tmp/link-host 2>/dev/null || echo "http://127.0.0.1:5244"
}

link_token() {
  cat /tmp/link-token 2>/dev/null || echo ""
}

# ---------- rclone 传输挂死看门狗 ----------
# 背景（2026-12-24，run 51629351154）：install emby 的 live 增量恢复中 rclone copy
# 传输到一半整体停摆（速率归零、日志静默、进程不退），既不报错也不退出，
# 一直挂到 job 6h 硬上限被平台 cancel，整轮零产出、Emby 停机 6 小时。
# rclone 自带重试只覆盖单请求级错误；连接半开/对端停发数据这类传输层停摆
# 会让它无限等待。策略：命令放独立会话（setsid）执行，每 30s 采样目标目录
# 字节数，连续 RCLONE_STALL_SEC（默认 900s）零增长 → 判定挂死 → 杀整个会话
# 返回 124，把控制权交回调用方既有的失败/兜底路径（收尾通知与自续触发都是
# if: always()，接力链条不会因此断）。
RCLONE_STALL_SEC="${RCLONE_STALL_SEC:-900}"

_bytes_of() { # $1=目录；du -sb 出字节数，失败按 0（连续 0 也算无增长）
  sudo du -sb "$1" 2>/dev/null | awk '{print $1}'
}

# run_guarded <watch_dir> <stall_sec> <cmd> [args...]
#   cmd 为单条命令；含管道的调用写成 run_guarded DIR SEC bash -c 'a | b'。
#   返回值 = 命令本身退出码；挂死被杀 = 124。stdout/stderr 暂存日志文件，
#   结束（无论成败）把末 40 行回吐到当前 stdout——Actions 日志里能看到最后
#   传输的文件名与 rclone -v 统计，便于取证。
run_guarded() {
  local dir="$1" limit="$2"; shift 2
  local log; log=$(mktemp /tmp/run-guarded.XXXXXX)
  # setsid：让命令独占新会话/进程组，kill -- -$pid 即整组（含管道对端与
  # rclone 子进程），绝不会误伤 workflow shell 本身。
  setsid bash -c 'exec "$@"' guard "$@" >"$log" 2>&1 &
  local pid=$! last cur stall=0 rc=0
  last=$(_bytes_of "$dir"); [ -n "$last" ] || last=0
  while kill -0 "$pid" 2>/dev/null; do
    sleep 30
    kill -0 "$pid" 2>/dev/null || break
    cur=$(_bytes_of "$dir"); [ -n "$cur" ] || cur=0
    if [ "$cur" -le "$last" ]; then
      stall=$((stall + 30))
      if [ "$stall" -ge "$limit" ]; then
        echo "::warning::看门狗：$dir 连续 ${stall}s 零字节增长（上限 ${limit}s），判定传输挂死，kill 会话 $pid"
        kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null
        sleep 10
        kill -KILL -- "-$pid" 2>/dev/null || true
        echo "--- 挂死前日志末 20 行 ---" >&2
        tail -n 20 "$log" >&2
        rm -f "$log"
        return 124
      fi
    else
      last=$cur; stall=0
    fi
  done
  wait "$pid" || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "⚠️ guarded 命令退出码 $rc，日志末 40 行：" >&2
    tail -n 40 "$log" >&2
  else
    tail -n 40 "$log"
  fi
  rm -f "$log"
  return "$rc"
}

# ---------- apt / 包安装超时保护 ----------
# 背景（2026-10-07，run 37640174494）：rclone-run 里的裸 `sudo apt-get update`
# 因 azure.archive.ubuntu.com 镜像不可达而挂住 6 小时，直到 job 6h 硬上限被 cancel，
# 后续 cloudflared / OpenList / odlink / Emby / ge2o / 预热 / 备份 全部 skipped，
# 整轮服务零产出。
# ⚠️ 铁律：任何 apt 调用必须带超时，且失败不得吃掉整轮预算。
#    一个挂住的镜像源足以让 5 小时的保留时长归零。
APT_TIMEOUT="${APT_TIMEOUT:-300}"

apt_update() { # 超时/失败均返回非 0，由调用方决定是否致命
  local rc=0
  timeout "$APT_TIMEOUT" sudo apt-get update || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "⚠️ apt-get update 超时或失败（rc=${rc}，上限 ${APT_TIMEOUT}s）——继续，不阻断本轮" >&2
    return 1
  fi
}

# $1=命令名 $2=deb 包名（缺省同 $1）
# 已存在就跳过 apt（常态：runner 镜像自带）；真正缺包才走 apt，且全程带超时。
ensure_apt_pkg() {
  local cmd="$1" pkg="${2:-$1}" rc=0
  if command -v "$cmd" >/dev/null 2>&1; then
    echo "✅ ${pkg} 已就绪（$(command -v "$cmd")），跳过 apt"
    return 0
  fi
  echo "📦 ${pkg} 未安装，apt 安装中（上限 ${APT_TIMEOUT}s）..."
  apt_update || true
  timeout "$APT_TIMEOUT" sudo apt-get install -y "$pkg" || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "⚠️ ${pkg} 安装失败/超时（rc=${rc}）" >&2
    return 1
  fi
  command -v "$cmd" >/dev/null 2>&1
}

# fuse3 探测：/dev/fuse 设备节点 + mount helper，两者缺一 rclone mount 都起不来。
# ⚠️ 坑：mount.fuse3 落在 /sbin 与 /usr/sbin，而 GitHub runner 的 PATH 不含这两处，
#      `command -v mount.fuse3` 恒失败 → 会误判成"没装"而反复走 apt。
#      必须按绝对路径逐个探，不能只靠 command -v。
have_fuse3() {
  [ -c /dev/fuse ] || return 1
  local h
  for h in /sbin/mount.fuse3 /usr/sbin/mount.fuse3 /bin/mount.fuse3 /usr/bin/mount.fuse3; do
    [ -x "$h" ] && return 0
  done
  return 1
}

# fuse3 是 rclone mount 的硬依赖，装不上必须让 step 失败（fail fast），
# 而不是带着残缺环境往下跑——否则后面挂载失败时的报错更难定位。
ensure_fuse3() {
  if have_fuse3; then
    echo "✅ fuse3 已就绪（/dev/fuse + mount helper 存在），跳过 apt"
    return 0
  fi
  echo "📦 fuse3 缺失，apt 安装中（上限 ${APT_TIMEOUT}s）..."
  apt_update || true
  timeout "$APT_TIMEOUT" sudo apt-get install -y fuse3 || {
    echo "❌ fuse3 安装失败：rclone mount 无法进行" >&2
    return 1
  }
  have_fuse3 || { echo "❌ fuse3 装完仍不可用" >&2; return 1; }
  echo "✅ fuse3 安装完成"
}
