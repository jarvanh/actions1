#!/usr/bin/env bash
# 停服结果采用每服务独立文件，避免并行分支对共享清单追加时发生漏项。

stop_summary_init() {
  local run_id="${1:-${GITHUB_RUN_ID:-local}}"
  local run_attempt="${2:-${GITHUB_RUN_ATTEMPT:-1}}"
  local root="${STOP_SUMMARY_TMPDIR:-${TMPDIR:-/tmp}}"

  STOP_OK_DIR="$root/openclaw-stop-ok-${run_id}-${run_attempt}"
  mkdir -p "$STOP_OK_DIR"
}

stop_summary_record_ok() {
  local key="$1"
  local service="$2"
  local note="$3"

  case "$key" in
    workbuddy|autoclaw|zcode2api|qingyan) ;;
    *) echo "unknown stop-summary service key: $key" >&2; return 2 ;;
  esac

  printf '<code>%s</code> · %s\n' "$service" "$note" > "$STOP_OK_DIR/$key"
}

stop_summary_collect_into() {
  local output="$1"
  local key

  : > "$output"
  # 固定顺序，避免条目顺序受各服务实际停止耗时影响。
  for key in workbuddy autoclaw zcode2api qingyan; do
    if [ -s "$STOP_OK_DIR/$key" ]; then
      cat "$STOP_OK_DIR/$key" >> "$output"
    fi
  done
}
