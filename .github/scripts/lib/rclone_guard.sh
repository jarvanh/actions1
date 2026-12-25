#!/bin/bash
# rclone 传输挂死看门狗（共享库）
#
# 被 emby.yml / jellyfin.yml / HomeAssistant.yml 等多个 workflow source 复用。
# 只定义函数、不设 shell 选项，避免污染调用方的 `set -euo pipefail` 语义。
#
# 背景（2026-12-24，run 51629351154）：emby install 步骤的 live 增量恢复中
# rclone copy 传输到一半整体停摆（速率归零、日志静默、进程不退），既不报错
# 也不退出，一直挂到 job 6h 硬上限被平台 cancel，整轮零产出、Emby 停机 6 小时。
# rclone 自带重试只覆盖单请求级错误；连接半开/对端停发数据这类传输层停摆
# 会让它无限等待。
#
# 用法约定：
#   - 下载方向（远端→本地）：run_guarded 监视本地目标目录字节数，
#     连续 RCLONE_STALL_SEC（默认 900s）零增长 → 判定挂死 → 杀整组返回 124。
#   - 上传方向（本地→远端）：本地目录不变，看门狗无效 → 用 timeout 加
#     「按体量放大的硬上限」（如小配置 600s、16GB 全量包 5400s）。
#   - 元数据调用（lsf/lsl/size/cat 小文件）：直接 timeout 120~300。
# 杀掉后控制权交回调用方既有的失败/兜底路径；接力型 workflow 的收尾通知与
# 自续触发都是 if: always()，链条不会因此断。

RCLONE_STALL_SEC="${RCLONE_STALL_SEC:-900}"

_bytes_of() { # $1=目录；du -sb 出字节数，失败按 0（连续 0 也算无增长）
  sudo du -sb "$1" 2>/dev/null | awk '{print $1}'
}

# run_guarded <watch_dir> <stall_sec> <cmd> [args...]
#   cmd 为单条命令；含管道的调用写成 run_guarded DIR SEC bash -c 'a | b'，
#   需要传变量的用 bash -c '... $1 ...' _ args 形式，避免引号嵌套出错。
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
