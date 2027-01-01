#!/bin/bash
# ===== OpenList 同步工具 — rclone 参数单点定义 =====
# 所有 rclone 参数集中在此修改，由 load_all.sh 在 L1 层最先加载
# （L0 是通知真源 telegram/tg_notify.sh，比本文件更早），
# workflow 各 step source /tmp/load_all.sh 后自动获得。

# sync_task 共用的默认 rclone 参数
# --retries 3 / --low-level-retries 5（2026-09-14 由 1/3 抬升）:
#   提高并发上传后必须给足重试，否则会撞 WebDAV 的 423 Locked——诊断实测
#   「新目录 × transfers=4 × retries1」失败 8/30，错误是
#   `Update mkParentDir failed: Locked: 423 Locked`（多个 worker 同时 mkdir
#   同一个尚不存在的目录，互相锁）；同条件下 retries=3 **全通过**，目录已存在时
#   retries=1 也全通过。rclone 自身的默认就是 --retries 3，此前的 1 是为了
#   "失败快暴露"，代价是并发一开就丢文件。
RCLONE_DEFAULT_FLAGS=(
  --progress
  --stats 15s
  --stats-one-line
  --ignore-errors
  --verbose
  --size-only
  --timeout 5m
  --contimeout 30s
  --retries 3
  --low-level-retries 5
  # --retries-sleep 30s（2027-01-02 加，治理 500 unchunked 空转）:
  #   沃盘上游时段性限流/故障表现为 `unchunked simple update failed:
  #   Internal Server Error: 500`（run 53126853077 单轮 1247 条）。
  #   rclone 默认 --retries-sleep 0s = 同一高压窗口内立即 3 连败，文件丢给下一轮。
  #   本机沙箱复现（01-02）: 同文件当时段 3 连败 → 稍后单发必成功（677KB/100MB/
  #   20 文件×8 并发/200 文件×16 并发全过）→ 500 是「时段性」非「结构性」。
  #   拉开重试间隔让文件在同轮自愈；3 次重试最多多花 2 分钟/文件。
  --retries-sleep 30s
)

# sync_task 特有参数（保留为空数组: 调用方展开 "${RCLONE_SYNC_TASK_FLAGS[@]}"，
# 删除数组本身会让未设置 nounset 之外的形态报错，故保留空壳而不是删掉定义）
#
# 不再使用任何 --delete-*（含 --delete-before / --delete-during / --delete-after）:
#   实测（run #12616, 2026-09-11）目标端删除与修复管线互相伤害:
#     - 上一轮以替代形态修复成功的文件，下一轮的 initial sync 把它们当
#       "源端没有的多余文件"删除（该轮 50 个 Deleted + 短哈希目录
#       f21d720a 被整个 Removing directory），随后 truth-check 又把同一批
#       文件判为缺失重新修复 —— 修一轮、删一轮，跨轮净进度为零。
#     - exclude 是文件级的（original + alternative 各一条），目录里只要混有
#       未记录文件就会被逐个删空，目录随之消失，受保护条目照样丢。
#     - 备份语义下目标端是"只增不减"的灾备副本，"源端删了目标端也要删"
#       从来不是需求；误删的代价远大于残留。
#   ⚠️ 纠正（2026-11-28 实测）：`rclone sync` 即使不带任何 `--delete-*`，默认仍会
#   删除目标端多余文件（`--delete-*` 只控制删除时机，不是删除开关）。因此本数组为空
#   并不等于「copy 语义」。真正保证「只增不减」的是 sync_engine.sh 对 OpenList 目标
#   改走 `rclone copy`；非 OpenList 目标仍走 sync，会按 sync 默认语义删除多余文件。
#   （恢复 gd 等非 openlist 远端前，必须先把该分支也改成 copy。）
# 另注: 更不可加 --delete-excluded —— filter 排除项是已修复文件的唯一保护，
#   它会连排除项一起删掉。删除语义已整体移除后该风险不复存在。
RCLONE_SYNC_TASK_FLAGS=()

# 一次性操作（修复/还原/切割等散点调用）的统一重试参数
# --timeout 各场景不同（2m/5m/10m/15m），由调用方追加在最后
RCLONE_RETRY_FLAGS=(
  --retries 3
  --low-level-retries 5
  --contimeout 30s
)
