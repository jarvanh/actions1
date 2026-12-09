# 目标符合性收口（2026-12-09）

用户重申【唯一目标】【唯一红线】后，对生产端做的一次对齐。原则：**注册表 16 对不动**，
把此前围绕目标开的三条岔路收掉，并把红线从「可选项」变成「生产硬约束」。

## 1. 红线：切分路径固定为「保留源件」

`split_on_sync_failure` → `preprocess_large_files` → `_delete_original_file` 在分片上传成功后
会对**源端**执行 `rclone deletefile`（`file_split.sh:233`）。开关 `OPENLIST_SPLIT_KEEP_SOURCE`
默认 `0` = 删源件，而生产此前**没有设置**它。

现有两道把关只降低概率，不满足红线：

| 关口 | 状态 |
|---|---|
| `OPENLIST_SPLIT_ON_SYNC_FAILURE` | 默认 `false`（workflow 输入暴露，可被手动打开） |
| 代码级硬闸 | 非 `openlist:*` 目标直接拒绝 |
| `OPENLIST_SPLIT_KEEP_SOURCE` | **未设 = 0 = 允许删源** ← 缺口 |

收口：`openlist.yml` 硬编码 `OPENLIST_SPLIT_KEEP_SOURCE: "1"`。即使有人把
`split_on_sync_failure` 打开，源端也不会被写。改成 `0` 属于红线变更，必须走代码评审。

## 2. 删掉两条越界 workflow

| 文件 | 为什么删 |
|---|---|
| `openlist-wopan176-direct-sync.yml` | 目标写 `openlist:wopan176`（**非** `wopan176Crypt`，明文），还会备份并删除 `wopan176Crypt` 的 marker —— 与「同步到注册的 4 个后端」不是同一目标 |
| `openlist-bench-purge.yml` | 常驻的**目标端删除**能力；一次性清理已完成，不该留在库里可随时再跑 |

## 3. `backend_filter` 不再重写注册表

旧实现：

```bash
SYNC_TASK_REGISTRY=("${_filtered[@]}")   # 把 16 对裁成子集
n=${#SYNC_TASK_REGISTRY[@]}
```

这等于运行时改动目标清单。改为**只在遍历时跳过**不匹配的对：

- 串行路径：取到 `_e` 后判 `_sync_backend_filtered`，不匹配则 `continue`；
- 并行路径：扫描 `_pick` 时同形跳过，记 `status=skipped`、不占并发槽；
- `SYNC_TASK_REGISTRY` 恒为 16 对，`n` 不再被改。

## 4. 回归

`test_backend_filter.sh` 补 3 条断言（5–7）锁死「注册表不得被重写 / 两条路径都有跳过分支」，
并做了阳性对照（把旧代码写进临时文件时断言必须命中），避免恒真假测试。

```
$ for t in .github/scripts/openlist/tests/test_*.sh; do bash "$t"; done
全部 PASS（含 test_backend_filter.sh 7/7、test_split_keep_source.sh 7/7）
```

## 5. 每轮必报 5 项（2026-12-09 补）

新增 `.github/scripts/openlist/sync_round_report.sh`，两段式：

| 函数 | 调用位置 | 作用 |
|---|---|---|
| `round_report_capture` | 同步 step，`trend_capture_remaining` 之后 | `PREVIEW_PENDING_MAP` / `PREVIEW_DEST_TOTAL_MAP` 只在该 shell 可见，必须此刻按后端根落盘 |
| `round_report_classify_errors` | 收尾 step，趋势通知之前 | 归类 `_sync_*.log` 的错误类型 |
| `round_report_collect` | 收尾 step | 读落盘 + marker + 熔断文件，输出 5 段 |
| `round_report_add_to_msg` | `sync_trend.sh` | 压成「📋 必报 5 项」分节（`tg_add_section` / `tg_add_entry`） |

5 项与数据源的对应：

| # | 报告项 | 数据源 |
|---|---|---|
| ① | 各后端 marker 写入（数量 / 带 `last_success` / 带 `last_refusal` / 最新 mtime） | `onedrive:/logs/sync_state`（只读 copy） |
| ② | 缺口（预览实测） | `PREVIEW_PENDING_MAP` → `ROUND_GAP_FILE` |
| ③ | 熔断后端 + 剩余 TTL + 弱证据 streak | `backend_dead.json` / `backend_dead_weak.json`（只读 cat） |
| ④ | 错误类型分布（500 unchunked / 409 / 403 / 1001 / 5xx / 其他） | 当轮 `_sync_*.log` |
| ⑤ | 目标端现有量 | `PREVIEW_DEST_TOTAL_MAP` → `ROUND_GAP_FILE` |

## 6. 主指标口径澄清

代码里主指标**本来就是预览口径**：`trend_capture_remaining` 从 `PREVIEW_PENDING_MAP`
汇总写入 `TREND_REMAINING_FILE`，趋势通知报「剩余未传」。

此前的问题是我**口头汇报**时改用 marker mtime 代替它 —— 这是汇报口径的错，
不是实现的错。现在 5 项报告把预览缺口显式列出，marker 只作为 ① 的辅助信息。

## 7. 主指标为何长期没有数据（2026-12-09 发现）

`trend.jsonl` 最近 5 轮 `remaining_bytes` **全为 null**：

```
47997280021  schedule   transferred=64.9GB  remaining=null
48050295336  dispatch   transferred=0.2GB   remaining=null
48116392603  schedule   transferred=87.8GB  remaining=null
48175768264  dispatch   transferred=8.4GB   remaining=null  pairs_synced=1/16
```

根因不是采集逻辑，而是**数据源被默认关掉了**：`skip_preview` 默认 `true`
（2026-09-14 为省 ~11% 预算而设），预览不跑 ⇒ `PREVIEW_PENDING_MAP` 为空 ⇒
`trend_capture_remaining` 按设计写 `unknown` ⇒ 主指标恒为 null。

连带后果：

| 用户定义 | 实际状态 |
|---|---|
| 主指标 = 预览「合计未同步字节」逐轮单调下降 | **无数据**（5 轮 null） |
| 完成判据② = 预览实测缺失字节 = 0 | **无法判定** |
| 完成判据① = marker `last_success` 非空且无 `last_refusal` | 可判定，但 `pairs_synced` 长期 0/16 |

收口：`skip_preview` 默认改回 `false`，并改写原注释（原注释写「用户决定跳过」，
与现在的目标矛盾，必须当场改写而不是留着）。代价 ~36 分钟/轮，换来
**进度可量化 + 完成可判定**。

## 8. 预览阻塞同步 —— 解法（2026-12-09）

**问题**: 预览是**串行**跑在主同步 step 里的（`TASK_PREVIEW_ONLY=1 run_all_tasks` 在
`run_all_tasks` 之前），16 对实测 ~36 分钟/轮 ≈ 6h 预算的 **11%**。开着预览就少传 11%
的时间；关掉预览则 `remaining_bytes` 恒为 null（12-08 起 5 轮皆 null），主指标与完成判据②
同时失效。

**解法：把预览搬到独立 workflow，同步零成本，指标照样有数。**

| 层 | 做法 |
|---|---|
| 主同步 | `skip_preview` 默认 **true** —— 不花一分钱预算，不阻塞 |
| 独立预览 | `openlist-preview.yml` 加 `schedule: 0 */3 * * *`（独立 concurrency 组、只读列举、`checkers=2`，不与主轮抢带宽） |
| 结果持久化 | 预览把逐后端缺口写成 `dropbox:self-hosted/openlist/preview_remaining.json`（**不写 onedrive** —— 红线只允许对源端只读） |
| 主指标 | `trend_capture_remaining` 本地无预览时回退读该文件；读不到才记 `unknown` |
| 5 项报告 | `round_report_collect` 的 ②⑤ 同口径回退，保证通知与趋势一致 |

三条边界（都有回归测试锁住）:

1. 回退取 `pairs[].pending_bytes` 合计；
2. 拿不到 → `unknown`，**绝不写 0**（0 会伪装成「剩余清零」）；
3. 结果损坏 → 同样 `unknown`。

代价权衡: 独立预览每 3h 一次，主轮 6h ⇒ 每轮至少拿到一次新鲜数据；
预览本身仍消耗一次 runner（180min 上限），但它跑在 `openlist-preview` 组，
不占 `openlist-singleton` 的唯一槽位，**不影响同步轮次推进**。

## 回归

```
$ for t in .github/scripts/openlist/tests/test_*.sh; do bash "$t"; done
全部 PASS（新增 test_round_report.sh 5/5）
$ bash skills/telegram-notify-audit/scripts/render_preview.sh
自动校验 16 项全部通过
```