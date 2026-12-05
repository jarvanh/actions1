# OpenList 并发根因与清理工具（2026-12-05）

本文记录 2026-12-05 这轮排查的两条结论：**大文件上传 500 的根因是并发**、**目标端残留的清理口径**。
所有数字来自当日实跑 run 日志与探针，不是推断。

## 一、500 unchunked 的根因：并发，不是大小、不是凭据

### 证据链

| 实验 | 结果 |
|---|---|
| 探针 run 47370867811（单文件、单流） | 2 GiB / **3 GiB** 走 WebDAV 整包 PUT **全部成功**（742s / 826s），后端落盘字节精确一致 ⇒ 大小不是墙 |
| 生产 run 47250795798（`transfers=6 × subdir_parallel=2` = 12 流） | `unchunked simple update failed: 500` **1415 行 / 606 文件** |
| 生产 run 47446647986（`2 × 1` = 2 流） | 同量级任务下 500 只剩 **20 行 / 4 文件**（降 98.6%），24 个 marker 中 21 个带 `last_success` |
| 并发探针 run 47473097458（12×512MiB 逐档） | `2`→11/12 落地 0×500；`4`→10/12、4×500；**`6`→12/12、0×500**；`8`→12/12、0×500 |

### 结论与默认值

- 该后端总带宽约 **4~5 MiB/s**，与流数基本无关（探针四档耗时 1248/1810/1356/1464s）——**带宽是天花板，并发只决定会不会撞 500**。
- 生产默认因此定为 `transfers=6`、`subdir_parallel=1`（单后端 6 流）、`pair_parallel=4`（同时覆盖 4 个后端，同后端仍串行）。
- 回退办法：workflow_dispatch 时显式传 `transfers` / `subdir_parallel` / `pair_parallel` 即可覆盖默认。

## 二、目标端残留：从「清不掉」到「可清」

### 为什么以前清不掉

1. `sync_engine.sh` 的镜像清理对短哈希形态**硬保护**（`^[0-9a-f]{8}\.[A-Za-z0-9]{1,8}$` 文件名、`^[0-9a-f]{8}$` 顶层目录）；
2. `sync_marker.sh` 的「已对齐收尾删除」`OPENLIST_CARRY_DELETE_ALIGNED` **默认关**（README §4 与 `test_marker_fixed.sh` 用例 8j 均如此约定），原名落位后只剔记录、不删远端 ⇒ 无记录孤儿。

实测（run 47207789352）：镜像清理候选 1485 个，**只删 37、保护放行 1448**。

### 现在的做法

新增 `openlist-cleanup` workflow + `cleanup_orphans.sh`，删除判据三条同时满足：

1. 短哈希形态（默认）或显式开启 `INCLUDE_PLAIN=1` 纳入「目标端有、源端无」的普通孤儿；
2. 未被该对任何 marker 的 `fixed_files[].alternative` 引用（还原唯一载体，绝不删）；
3. 源端**没有**同相对路径文件，且源端列举必须成功（失败则该对整轮跳过）。

另有两道硬闸：`候选/目标端文件数 > 30%` 视为列举异常拒绝删除（`OPENLIST_CLEANUP_MAX_RATIO` 可放行）；候选生成失败时脚本 `exit 5`。
删除用 `rclone delete --files-from` 批量执行（逐文件 deletefile 2178 个要 1~2 小时，批量后 11 分钟）。

### 实测战果（2026-12-05）

5 批共删 **7360 个文件 / 约 383 GiB**，失败 0；剩余候选基本为 0。

## 三、熔断参数

- `OPENLIST_BACKEND_DEAD_TTL`：4h → **30min**（弱证据 streak 曾累到 8，每轮 4h 熔断会让 7 个同步对整轮闲置）；
- `OPENLIST_BACKEND_DEAD_THRESHOLD`：3 → **5** 轮。

## 四、切分路径的红线

`split_on_sync_failure` 的分片上传成功后会 `rclone deletefile` **删除源端原件**，与「绝对不能修改源端」冲突。
新增 `OPENLIST_SPLIT_KEEP_SOURCE=1`：只切分上传、保留源件，返回码 2 由调用方按「保留成功」处理。默认仍为 0（历史行为）。