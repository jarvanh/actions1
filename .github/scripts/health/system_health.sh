#!/bin/bash
# 系统级健康看门狗（2026-11-10 引入）
#
# 背景：2026-11-09 ubuntu-latest 漂移到 26.04 后，/dropbox 挂载被 AppArmor 拒绝，
# 连锁导致 cloudflared 凭据缺失、隧道空转 3 小时、看板 1033 —— 全过程没有任何
# TG 通知，只能等主人自己发现。本脚本按固定间隔检查关键前提，状态变化时告警。
#
# 用法：
#   system_health.sh            # 检查一次，状态变化才发 TG（定时器调用）
#   system_health.sh --force    # 无论是否变化都发（人工验证用）
#   system_health.sh --quiet    # 只打印探测摘要，不发 TG、不落状态（本机调试）
#   system_health.sh --print    # 打印完整 TG 消息后退出（版式预览，不发 TG/不落状态）
#
# 判定项（任一 FAIL 即异常）：
#   - /dropbox 是否挂载（持久化真源，缺了凭据/看板/配置全丢）
#   - rclone-dropbox 服务是否 active
#   - cftun-* 隧道是否 active；并按 tunnels.conf 反向核对「源站在听却无单元」
#     （从未安装的隧道也要能发现 —— 那正是 Cloudflare 1033 的静默形态）
#   - quota-board 是否 active 且 8321 在听
#   - OpenClaw gateway 18789 是否在听
#
# 状态文件 /tmp/system-health-state（签名/时间戳/是否真的告过警/上次异常明细），只在
# 「正常→异常」「异常组合变化」「异常→恢复」时发送，避免每 5 分钟刷屏；异常持续时
# 每 6 小时补一条提醒。恢复通知只列「确实告过警」的项，绝不凭签名臆测。
set -u

TG_LIB="${TG_LIB:-$HOME/.openclaw/bin/tg_notify.sh}"
STATE="${HEALTH_STATE:-/tmp/system-health-state}"
FORCE=0; QUIET=0; PRINT=0
for a in "$@"; do
  case "$a" in
    --force) FORCE=1 ;;
    --quiet) QUIET=1 ;;
    --print) PRINT=1 ;;
  esac
done

fails=()
ok_notes=()

# 1) /dropbox 挂载
if mountpoint -q /dropbox 2>/dev/null; then
  ok_notes+=("mount=ok")
else
  fails+=("❌ /dropbox 未挂载（持久化状态不可用）")
fi

# 2) rclone-dropbox 服务
st=$(systemctl --user is-active rclone-dropbox 2>/dev/null || true)
if [ "$st" = active ]; then ok_notes+=("rclone=$st"); else fails+=("❌ rclone-dropbox: ${st:-unknown}"); fi

# 2.5) /dropbox 依赖方（2026-11-10 qoder 失联事故）：rclone 重启后 fuse 连接换代，
# 容器 bind（qoder2api /app/accounts、trae2api /app/data）与早于挂载启动的常驻服务
# 会握旧句柄 —— qoder 面板读不到密码哈希 → 401→429，看板误报「数据源失联」。
# 这里每 5 分钟体检一次，发现 stale 自动重建/重启，修不好才告警。
DEPS="$HOME/.openclaw/bin/dropbox_dependents.sh"
if [ -x "$DEPS" ]; then
  # 宽限期（与 dropbox_dependents.sh 的 GRACE 同源，不重复定义）：rclone 刚重启时
  # 依赖方短暂 stale 是必然过渡态，部署步骤还没轮到；此时告警会在每次挂载换代后
  # 刷一条（2026-12-04 11:29 实测）。宽限内不判失败，只记状态。
  deps_grace=$("$DEPS" grace 2>/dev/null || true)
  deps_age=$("$DEPS" mount-age 2>/dev/null || true)
  case "$deps_grace" in ''|*[!0-9]*) deps_grace=180 ;; esac
  case "$deps_age" in ''|*[!0-9]*) deps_age=999999 ;; esac
  if "$DEPS" check >/dev/null 2>&1; then
    ok_notes+=("dropbox-deps=ok")
  elif [ "$deps_age" -lt "$deps_grace" ]; then
    ok_notes+=("dropbox-deps=启动期 ${deps_age}s(<${deps_grace}s)")
  elif "$DEPS" heal >/dev/null 2>&1 && "$DEPS" check >/dev/null 2>&1; then
    ok_notes+=("dropbox-deps=自动重建")
  else
    fails+=("❌ /dropbox 依赖方仍失效（容器 bind / 服务早于挂载）")
  fi
fi

# 启动期豁免：看板/gateway 在 job 前 ~40 分钟本来就还没起（Mount Dropbox 早于它们），
# 这段时间只盯挂载与隧道，避免开机就误报。以 PID 1 启动时刻作为 job 起点
#（hosted runner 的 PID 1 随 job 启动，与 tg_add_footer 的时长兜底同口径）。
boot_age_min=$(( ( $(date +%s) - $(stat -c %Y /proc/1 2>/dev/null || date +%s) ) / 60 ))
# 测试口：用于核对启动期豁免之后的分支（与 --force/HEALTH_SIMULATE_FAIL 同款，生产不设置）
[ -n "${HEALTH_BOOT_AGE_MIN:-}" ] && boot_age_min="$HEALTH_BOOT_AGE_MIN"

# 交接切换窗口（2026-11-11）：cutover 会先把本机看门狗停掉，但**在途的 oneshot**
# 可能已经开始探测 —— 服务刚停、它探测完就发告警（实测 21:22 误报「18789 未监听
# + 7/8」）。cutover 在停服务前落 /tmp/openclaw-handoff/switching，存在即静默。
# --force 是人工验证口，仍照常跑。
if [ -f /tmp/openclaw-handoff/switching ] && [ "$FORCE" = 0 ]; then
  echo "[health] $(TZ=Asia/Shanghai date '+%F %T') handoff=切换中（服务为故意停止），跳过本轮"
  exit 0
fi

# 3) cloudflared 隧道 —— 先按清单补齐缺失单元，再自愈已安装单元，最后判定
# 2026-11-10：平行会话跑 handoff 测试时 cutover.sh 会真的 stop 生产隧道（测试隔离缺陷），
# 隧道被停后不会自己回来。这里先 start 一次，3 秒后复检，仍起不来才告警。
#
# 2026-11-11：原实现只查「已安装」的 cftun-*，对「从未安装」完全失明 —— qb 因
# ensure 落在看板就绪之前被静默跳过，qb.<VD>.eu.org 报 Cloudflare 1033，而本脚本
# 连续三轮 fails=0（实测）。改为按 tunnels.conf 反向核对：源站端口在听却没有单元
# = 公网入口缺失，先调 tunnels.sh ensure 自愈一次，仍缺失才告警。
if [ "$boot_age_min" -ge 40 ]; then
  tun_sh=""
  # 候选路径（2026-11-25 修）：仓库 actions→actions1 改名后，原 "$HOME/ar6" 已失效，
  # "$HOME"/* 只展开一级目录（匹配不到 work/actions1/actions1）→ 定时器上下文
  # （无 GITHUB_WORKSPACE）整段反向核对静默跳过。实测 2026-11-25 轮换后
  # cftun-syncthing 缺失 2h+ 而本脚本连续 fails=0（盲区实锤）。
  # 现补 work/*/* 通配与 ~/.openclaw/dsh/repo 持久 clone（VM 轮换不清）。
  for cand in "${GITHUB_WORKSPACE:-}" \
              "$HOME"/work/*/* \
              "$HOME/.openclaw/dsh/repo" \
              "$HOME/ar6" "$HOME"/*; do
    [ -n "$cand" ] && [ -f "$cand/.github/scripts/tunnels/tunnels.sh" ] \
      && { tun_sh="$cand/.github/scripts/tunnels/tunnels.sh"; break; }
  done
  if [ -n "$tun_sh" ] && [ -f "$(dirname "$tun_sh")/tunnels.conf" ]; then
    while IFS='|' read -r t_name t_args t_port; do
      case "$t_name" in ''|\#*) continue ;; esac
      # 源站不在听 → 这条隧道不是本机职责（清单含其他 workflow 的条目）
      [ -n "$t_port" ] || continue
      (exec 3<>/dev/tcp/127.0.0.1/"$t_port") 2>/dev/null || continue
      t_unit="cftun-${t_name}.service"
      # 用 LoadState 判断「是否已安装」——不能读单元文件本身（root 600，runner 无权读，
      # `systemctl cat` 会 Permission denied → 把已存在的单元误判成缺失并重复 ensure）
      [ "$(systemctl show -p LoadState --value "$t_unit" 2>/dev/null)" = loaded ] && continue
      bash "$tun_sh" ensure "$t_name" >/dev/null 2>&1 || true
      sleep 2
      if systemctl is-active --quiet "$t_unit" 2>/dev/null; then
        ok_notes+=("${t_name}=补齐(源站 :${t_port} 在听、单元曾缺失)")
      else
        fails+=("❌ ${t_name}: 源站 :${t_port} 在听但公网隧道缺失（Cloudflare 1033）")
      fi
    done < "$(dirname "$tun_sh")/tunnels.conf"
  fi
fi

units=$(systemctl list-units --all --plain --no-legend 'cftun-*.service' 2>/dev/null | awk '{print $1}' | sed 's/\.service$//')
healed=0
for u in $units; do
  st=$(systemctl is-active "$u" 2>/dev/null || true)
  if [ "$st" != active ]; then
    sudo systemctl start "$u" >/dev/null 2>&1 && healed=1
  fi
done
if [ "$healed" = 1 ]; then
  sleep 3
  ok_notes+=("tunnels=自动拉起")
fi
for u in $units; do
  st=$(systemctl is-active "$u" 2>/dev/null || true)
  [ "$st" = active ] && ok_notes+=("$u=active") || fails+=("❌ $u: ${st:-unknown}")
done
if [ -z "$units" ]; then
  # 2026-11-11 修：隧道单元由「Run Cloudflared Tunnel」/AI 网关步骤安装，交接继任者
  # 开机时必然一个都没有（hostname 还是 openclaw-next）。此前无宽限 → 开机即告警
  # 「未发现任何 cftun-* 隧道单元」（13:08 误报实测）。与 board/gateway 同款启动期豁免。
  if [ "$boot_age_min" -lt 40 ]; then
    ok_notes+=("tunnels=skip(启动期 ${boot_age_min}m，尚未安装)")
  else
    fails+=("❌ 未发现任何 cftun-* 隧道单元（已运行 ${boot_age_min}m）")
  fi
fi


# 4) quota-board
# 一次性自愈：看板依赖 /dropbox 上的 board.py，挂载抖动后会 exit 120 且自己起不来
if [ "$boot_age_min" -ge 40 ] && ! systemctl --user is-active quota-board >/dev/null 2>&1; then
  systemctl --user start quota-board >/dev/null 2>&1 || true
  sleep 2
fi
if [ "$boot_age_min" -lt 40 ] && ! systemctl --user is-active quota-board >/dev/null 2>&1; then
  ok_notes+=("board=skip(启动期 ${boot_age_min}m)")
elif systemctl --user is-active quota-board >/dev/null 2>&1; then
  if ss -ltn 2>/dev/null | grep -q '127\.0\.0\.1:8321'; then
    ok_notes+=("board=ok")
  else
    fails+=("❌ quota-board active 但 8321 未监听")
  fi
else
  fails+=("❌ quota-board 未运行")
fi

# 5) gateway 端口
if ss -ltn 2>/dev/null | grep -q '127\.0\.0\.1:18789'; then
  ok_notes+=("gateway=ok")
elif [ "$boot_age_min" -lt 40 ]; then
  ok_notes+=("gateway=skip(启动期 ${boot_age_min}m)")
else
  fails+=("❌ OpenClaw gateway 18789 未监听")
fi

# 6) 其余服务入口（8 个端口，一次性快照）
# 2026-11-11：单元 active ≠ 用户能用。qb 事件里看板单元一直 active、8321 也在听，
# 但公网隧道根本不存在；同理任何网关「进程活着却没在听」也只在端口上看得见。
# 判据复用 full-ready.sh --check（与「整体上线」同一份端口表，避免两处漂移）。
if [ "$boot_age_min" -ge 40 ]; then
  fr=""
  # 首选项：与本脚本同目录（install_health_watchdog.sh 会把 full-ready.sh 装到
  # ~/.openclaw/bin）—— 定时器环境没有 GITHUB_WORKSPACE，只靠仓库路径会静默跳过。
  for cand in "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/full-ready.sh" \
              "${GITHUB_WORKSPACE:+$GITHUB_WORKSPACE/.github/scripts/handoff/full-ready.sh}" \
              "$HOME"/*/*/.github/scripts/handoff/full-ready.sh \
              "$HOME"/*/.github/scripts/handoff/full-ready.sh; do
    [ -n "$cand" ] && [ -f "$cand" ] && { fr="$cand"; break; }
  done
  if [ -n "$fr" ]; then
    if out=$(bash "$fr" --check 2>&1); then
      ok_notes+=("services=8/8")
    else
      fails+=("❌ ${out#⚠️ }")
    fi
  else
    ok_notes+=("services=skip(未找到 full-ready.sh)")
  fi
fi

# 6b) zcode2api SQLite 完整性（2026-12-08 防损坏第 5 道防线 · 运行健康检查）
# 端口在听不代表数据库健康：12-08 事故里坏库的特征是「文件头声明页数 × 页大小
# ≠ 实际文件大小」，且 PRAGMA 报 malformed。这里只读检查，命中即告警，
# 并阻止把可疑库继续当正常快照传播（由归档侧 fail-closed 兜底）。
if [ "$boot_age_min" -ge 5 ]; then
  Z2A_DB="/tmp/local_zcode2api/data/accounts.db"
  if [ -f "$Z2A_DB" ] && command -v sqlite3 >/dev/null 2>&1; then
    z2a_size_ok=$(python3 - "$Z2A_DB" 2>/dev/null <<'PY' && echo ok || echo bad
import os, struct, sys
p = sys.argv[1]
try:
    with open(p, 'rb') as f:
        h = f.read(100)
    if len(h) < 100 or h[:16] != b'SQLite format 3\x00':
        raise SystemExit(1)
    pf = struct.unpack('>H', h[16:18])[0]
    ps = 65536 if pf == 1 else pf
    declared = struct.unpack('>I', h[28:32])[0]
    if ps <= 0 or declared <= 0 or os.path.getsize(p) != declared * ps:
        raise SystemExit(1)
except Exception:
    raise SystemExit(1)
PY
)
    z2a_qc=$(sqlite3 -readonly "$Z2A_DB" 'PRAGMA quick_check;' 2>/dev/null | head -n 1)
    if [ "$z2a_size_ok" != "ok" ] || [ "$z2a_qc" != "ok" ]; then
      fails+=("❌ zcode2api accounts.db 完整性异常（size=$z2a_size_ok quick=$z2a_qc）；禁止归档该库")
    else
      ok_notes+=("z2a_db=ok")
    fi
  elif [ ! -f "$Z2A_DB" ]; then
    ok_notes+=("z2a_db=skip(未部署)")
  fi
fi

# 测试口：只用于核对版式（HEALTH_SIMULATE_FAIL="a|b"），生产不设置
if [ -n "${HEALTH_SIMULATE_FAIL:-}" ]; then
  IFS='|' read -ra _sim <<< "$HEALTH_SIMULATE_FAIL"
  for _f in "${_sim[@]}"; do fails+=("❌ $_f"); done
fi

# 展示时间统一东八区（规范 · 日期与相对时间）。hosted runner 系统时区是 UTC，
# date -u 直出会比北京时间早 8 小时，主人对不上。
now=$(TZ=Asia/Shanghai date '+%Y-%m-%d %H:%M（东八区）')
# 空异常列表的签名口径必须与 signature 完全一致（printf 输出一个换行）。
# 2026-11-10 事故：此处曾写成 md5('')，与 md5("\n") 永不相等，于是每次全绿都被
# 判成「从异常恢复」，每 5 分钟发一条假恢复通知（"此前异常"根本不存在）。
EMPTY_SIG=$(printf '%s\n' "" | md5sum | cut -d' ' -f1)
signature=$(printf '%s\n' "${fails[@]:-}" | md5sum | cut -d' ' -f1)

# 状态文件四段：签名 / 时间戳 / 是否真的发过告警(0|1) / 上次异常明细（逐行）。
# 旧版两行格式读进来 notified=0、无明细，不会误触发恢复通知。
prev_sig=""; prev_at=0; prev_notified=0; prev_fails=()
if [ -f "$STATE" ]; then
  mapfile -t _st < "$STATE" 2>/dev/null || _st=()
  prev_sig=${_st[0]:-}; prev_at=${_st[1]:-0}; prev_notified=${_st[2]:-0}
  prev_fails=("${_st[@]:3}")
  case "$prev_at" in ''|*[!0-9]*) prev_at=0 ;; esac
  [ "$prev_notified" = 1 ] || prev_notified=0
fi

echo "[health] $now fails=${#fails[@]} ${ok_notes[*]}"
[ ${#fails[@]} -eq 0 ] || printf '  %s\n' "${fails[@]}"

# --quiet 是调试口，不落状态，避免测试结果污染下一轮真实判定
if [ "$QUIET" = 1 ]; then exit 0; fi

should_send=0; kind=""
if [ ${#fails[@]} -gt 0 ]; then
  kind="alert"; should_send=1
  [ "$FORCE" = 0 ] && [ "$signature" = "$prev_sig" ] && should_send=0
  # 持续异常：每 6 小时补一条，避免彻底静默
  if [ "$FORCE" = 0 ] && [ "$should_send" = 0 ] && [ $(( $(date +%s) - prev_at )) -ge 21600 ]; then should_send=1; fi
elif [ "$prev_notified" = 1 ] && [ ${#prev_fails[@]} -gt 0 ]; then
  # 只有「确实告过警」才允许说恢复，并列出恢复了什么
  kind="recover"; should_send=1
elif [ "$FORCE" = 1 ]; then
  # 人工验证：全绿就报全绿，不编造「此前异常」
  kind="ok"; should_send=1
fi
[ "$should_send" = 1 ] || exit 0

# ── 发送 ────────────────────────────────────────────────────────────
# 只在状态变化时发；凭据缺失时把内容打到 stdout（journal 可查），不静默吞掉。
if [ ! -f "$TG_LIB" ]; then
  echo "[health] ⚠️ 缺少 $TG_LIB，跳过 TG 通知"
  exit 0
fi
# shellcheck disable=SC1090
source "$TG_LIB"

host=$(hostname 2>/dev/null || echo runner)
# 版式真源：docs/telegram-notify.md
#   - 机器值（主机名/Run ID）走 tg_add_path（<code> 等宽）
#   - 清单走 tg_add_section + tree_lines（唯一条目前缀），不用 tg_add_block 铺平文本
#   - 原始输出才用 <pre>（规范 · 告警通知），且作为正文最后一块
#   - 常驻服务没有 run 上下文，收尾用 🕒 报告时刻（规范 · 收尾区「常驻服务例外」）
#   - 计数放分节标题 " · N"
msg=""
if [ "$kind" = "recover" ]; then
  tier=""
  tg_add_title msg "✅ 系统健康恢复"
  tg_add_path msg "主机" "$host"
  tg_add_section msg "🔍 已恢复 · ${#prev_fails[@]}"
  _lines=""
  for f in "${prev_fails[@]}"; do
    _lines+="$(escape_html "${f#❌ }")"$'\n'
  done
  tg_add_block msg "$(tree_lines "${_lines%$'\n'}")"
elif [ "$kind" = "ok" ]; then
  tier=""
  tg_add_title msg "✅ 系统健康正常"
  tg_add_path msg "主机" "$host"
  tg_add_note msg "全部检查项通过"
else
  tier="alert"
  tg_add_title msg "🚨 系统级故障 · ${#fails[@]} 项"
  tg_add_path msg "主机" "$host"
  tg_add_section msg "🔍 异常 · ${#fails[@]}"
  _lines=""
  for f in "${fails[@]}"; do
    _lines+="$(escape_html "${f#❌ }")"$'\n'
  done
  tg_add_block msg "$(tree_lines "${_lines%$'\n'}")"
  tg_add_kv msg "其余检查项" "${#ok_notes[@]} 项正常"
fi
# 常驻服务收尾：报告时刻，不用 ⏱ 已运行
case "$msg" in
  *$'\n') tg_append msg $'\n' ;;
  *) tg_append msg $'\n\n' ;;
esac
tg_append msg "🕒 ${now}"$'\n'

if [ "$PRINT" = 1 ]; then
  printf '%s\n' "$msg"
  exit 0
fi
# 2026-11-14：发送前**复检**切换标记。开头的检查只能挡住「标记已存在时才开跑」的
# 轮次；已在跑的这一轮会探完才发现隧道/服务刚被 cutover 停掉，然后照常发送
#（实测 11-14 05:30 一条 ai-api 530 误报）。所以真正发送前再看一眼，处于交接
# 窗口就整轮静默（不改状态文件，新 VM 会接管后续告警）。
if [ -f /tmp/openclaw-handoff/switching ] && [ "$FORCE" = 0 ]; then
  echo "[health] $(TZ=Asia/Shanghai date '+%F %T') handoff=切换中（发送前复检），抑制本轮发送"
  exit 0
fi
# 发送成功才落状态：失败时保留旧状态，下一轮同一判据会重试；告警成功才允许后续
# 发「恢复」，不会出现「没告警却报恢复」。
if send_tg "$msg" "${tier:-}"; then
  if [ "$kind" = "alert" ]; then
    { printf '%s\n%s\n1\n' "$signature" "$(date +%s)"; printf '%s\n' "${fails[@]}"; } > "$STATE" 2>/dev/null || true
  else
    printf '%s\n%s\n0\n' "$EMPTY_SIG" "$(date +%s)" > "$STATE" 2>/dev/null || true
  fi
else
  echo "[health] ⚠️ TG 发送失败（凭据或网络），状态未更新，下一轮重试"
fi
