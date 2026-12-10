#!/usr/bin/env bash
# ensure-miniapp-menu.sh — 额度看板 Mini App 入口（TG 菜单按钮）幂等重建
#
# 背景（为什么存在）：
#   菜单按钮本体只存在 Telegram 服务端，不在任何本地持久化载体里。
#   2026-10-09 实测丢过一次、靠人工重设；2026-10-19 起由本脚本每轮 runner
#   幂等重建（workflow「Run quota-board」步骤调用）。
#   ⚠️ 2026-10-22 发现脚本本体曾长期缺失（commit 1e30239 只入库了调用），
#   自愈安全网空转 3 天 —— 本次重写并直接入库本仓库（B 类真源），
#   不再依赖 workspace 副本，runner 重置也冲不掉。
#
# 动作（幂等，重复执行无害）：
#   1) @openclaw_sb_bot → 设默认 web_app 按钮「📊 看板」→ {QB_URL_BASE}/p/<QUOTA_BOARD_TOKEN>/（并清掉本私聊的 chat 级覆盖）
#   2) @sbsbsbsbsb_openclaw_bot（旧入口 bot）→ 清成 type=commands，避免双入口
#   3) @openclaw_sb_bot → 读回校验；若 chat 级未生效则清掉该 chat 的菜单覆盖（回到默认按钮）
#
# 凭据来源：~/.openclaw/.env（随 openclaw.tar.gz 归档每轮恢复）
#   TELEGRAM_BOT_TOKEN_OPENCLAW_SB_BOT / TELEGRAM_BOT_TOKEN_SBSBSBSBSB_OPENCLAW_BOT / QUOTA_BOARD_TOKEN
#   TELEGRAM_CHAT_ID（决定按钮挂在哪个会话；缺失时 Telegram 会写到默认 chat，行为不可控）
# 环境变量：
#   QB_URL_BASE  — 必填，看板的公网基址（workflow 用 secrets.VD 拼）；未设置时打印原因并退出 0（跳过重建）

set -euo pipefail

ENV_FILE="${HOME:-/home/runner}/.openclaw/.env"
# 默认值不再硬编码 VD 域：必须由调用方注入 QB_URL_BASE（workflow 用 secrets.VD 拼）
QB_URL_BASE="${QB_URL_BASE:-}"

if [ -z "$QB_URL_BASE" ]; then
  echo "❌ 未设置 QB_URL_BASE，跳过（避免把 VD 域写死在公开仓库）" >&2
  exit 0
fi

[ -f "$ENV_FILE" ] || { echo "❌ $ENV_FILE 不存在，无法取 token，跳过"; exit 0; }
# shellcheck disable=SC1090
source "$ENV_FILE"

SB_TOKEN="${TELEGRAM_BOT_TOKEN_OPENCLAW_SB_BOT:-}"
OLD_TOKEN="${TELEGRAM_BOT_TOKEN_SBSBSBSBSB_OPENCLAW_BOT:-}"
QB_TOKEN="${QUOTA_BOARD_TOKEN:-}"

if [ -z "$SB_TOKEN" ] || [ -z "$QB_TOKEN" ]; then
  echo "❌ .env 缺 TELEGRAM_BOT_TOKEN_OPENCLAW_SB_BOT 或 QUOTA_BOARD_TOKEN，跳过重建"
  exit 0
fi

API="https://api.telegram.org/bot"

# 脱敏：日志不回显 bot token 与 Mini App 路径 token。
# 2026-12-04 修复：此前三处调用 redact，但全脚本从未定义它——回读失败时
# 日志抛 `redact: command not found`，且把「实际 URL」吞成空串，排查时看不到真值。
redact() {
  local s="$1"
  [ -n "${SB_TOKEN:-}" ] && s="${s//$SB_TOKEN/<bot-token>}"
  printf '%s' "$s" | sed -E 's#(/p/)[A-Za-z0-9_-]+#\1<token>#g'
}
QB_URL="${QB_URL_BASE}/p/${QB_TOKEN}/"

# ⚠️ setChatMenuButton 不得传 "chat_id": null（实测 400 invalid chat_id）；
# 不传 chat_id 才是「默认全局菜单」语义（实测 ok:true）。
payload_web_app=$(printf '{"menu_button":{"type":"web_app","text":"📊 看板","web_app":{"url":"%s"}}}' "$QB_URL")
payload_commands='{"menu_button":{"type":"commands"}}'

# Telegram API 调用：带退避重试（2026-12-03 事故）
#   16:10 那轮 getChatMenuButton 遇到一次 `curl: (35) Recv failure: Connection
#   reset by peer`，旧实现 `|| true` 后把空响应当成「按钮没设上」→ ::warning::
#   误报。网络瞬时抖动不该等于功能故障：这里对 000/5xx 退避重试 3 次，
#   只有 HTTP 200 且 ok:true 才算成功；HTTP 200 但 ok:false 属确定性失败，不重试。
tg_api() {
  local token="$1" method="$2" body="$3" tag="$4"
  local attempt=1 max_attempts=3 resp http_code wait
  while [ "$attempt" -le "$max_attempts" ]; do
    resp=$(curl -sS -m 20 -w $'\n%{http_code}' -X POST "${API}${token}/${method}" \
      -H 'Content-Type: application/json' -d "$body" 2>&1) || true
    http_code="${resp##*$'\n'}"
    resp="${resp%$'\n'*}"
    case "$http_code" in
      200)
        if printf '%s' "$resp" | grep -q '"ok":true'; then
          return 0
        fi
        echo "❌ ${tag} ${method} 返回异常: $(redact "$resp")"
        return 1
        ;;
      *)
        if [ "$attempt" -lt "$max_attempts" ]; then
          wait=$((attempt * 2))
          echo "⚠️ ${tag} ${method} 网络/HTTP 异常（HTTP ${http_code:-?}），${wait}s 后重试（${attempt}/${max_attempts}）"
          sleep "$wait"
          attempt=$((attempt + 1))
          continue
        fi
        echo "❌ ${tag} ${method} 请求失败（重试 ${max_attempts} 次仍失败，HTTP ${http_code:-?}）: $(redact "$resp" | tail -n 1)"
        return 1
        ;;
    esac
  done
  return 1
}

rc=0
if tg_api "$SB_TOKEN" setChatMenuButton "$payload_web_app" "openclaw_sb_bot(web_app)"; then
  echo "✅ openclaw_sb_bot(web_app) 菜单按钮已重建"
else
  rc=1
fi
# 旧 bot 清理属尽力而为：缺 token 或失败不阻断主入口判定
if [ -n "$OLD_TOKEN" ]; then
  if tg_api "$OLD_TOKEN" setChatMenuButton "$payload_commands" "sbsbsbsbsb_openclaw_bot(commands)"; then
    echo "✅ sbsbsbsbsb_openclaw_bot(commands) 菜单按钮已重建"
  else
    echo "⚠️ 旧 bot 清理失败（不影响主入口）"
  fi
else
  echo "⚠️ .env 无旧 bot token，跳过双入口清理"
fi

# 清掉 chat 级覆盖（2026-11-23 事故）：chat 级菜单按钮优先级高于默认菜单。
# 历史上给本私聊手工设过旧 token 的 web_app 覆盖，token 轮换后一直 403，
# 而本脚本只重建默认菜单、碰不到它。只传 chat_id 不传 menu_button = 删除覆盖，
# 客户端回落使用上面重建的默认菜单（单一真源，避免下次轮换再残留）。
CHAT_ID="${TELEGRAM_CHAT_ID:-}"
case "$CHAT_ID" in
  ''|*[!0-9]*) : ;;
  *)
    # chat 级按钮优先级高于默认菜单：清不掉意味着客户端可能仍显示旧 token 的按钮，
    # 这是真故障（不是「不影响」），必须计入 rc。
    if tg_api "$SB_TOKEN" setChatMenuButton "{\"chat_id\":${CHAT_ID}}" "chat ${CHAT_ID} 按钮覆盖"; then
      echo "🧹 已清除 chat ${CHAT_ID} 的按钮覆盖（回落默认菜单）"
    else
      echo "❌ 清除 chat ${CHAT_ID} 按钮覆盖失败（chat 级覆盖优先级更高，客户端可能仍显示旧按钮）"
      rc=1
    fi
    ;;
esac

# 回读校验：主入口当前值必须 == 期望
#   · 期望 URL 末尾带 /（app.html 相对路径依赖，2026-10-27 教训）→ 用精确比较，不用 grep 正则
#   · 请求本身失败（连接重置等）与「读到了但不是看板」分开报，避免再次把网络抖动
#     误报成按钮故障。
verify_ok=0
verify_state=""
for attempt in 1 2 3; do
  verify=$(curl -sS -m 20 -w $'\n%{http_code}' "${API}${SB_TOKEN}/getChatMenuButton" \
    -H 'Content-Type: application/json' -d '{}' 2>&1) || true
  http_code="${verify##*$'\n'}"
  verify="${verify%$'\n'*}"
  if [ "$http_code" = "200" ] && printf '%s' "$verify" | grep -q '"ok":true'; then
    got_url=$(printf '%s' "$verify" | sed -n 's/.*"url":"\([^"]*\)".*/\1/p')
    if [ "$got_url" = "$QB_URL" ]; then
      verify_ok=1
      break
    fi
    verify_state="mismatch"
    echo "⚠️ 回读 URL 不匹配（实际 $(redact "${got_url:-<无 url 字段>}")），重试（${attempt}/3）"
  else
    verify_state="network"
    echo "⚠️ 回读请求失败（HTTP ${http_code:-?}），重试（${attempt}/3）"
  fi
  [ "$attempt" -lt 3 ] && sleep $((attempt * 2))
done
if [ "$verify_ok" = 1 ]; then
  echo "🔎 回读校验通过：web_app 指向 ${QB_URL_BASE}/p/<token>/"
elif [ "$verify_state" = "network" ]; then
  echo "❌ 回读校验失败：Telegram API 请求连续失败（网络原因），无法确认按钮状态"
  rc=1
else
  echo "❌ 回读校验失败：菜单按钮未设置为看板"
  rc=1
fi

exit $rc
