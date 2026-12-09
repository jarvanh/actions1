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

## 仍未收口

| 项 | 说明 |
|---|---|
| 主指标 | 仍用 marker mtime；应改为预览 workflow 的「合计未同步字节」逐轮单调下降 |
| 每轮 5 项报告 | ①marker 写入 ②缺口对比 ③熔断 TTL ④错误类型分布 ⑤目标端增量 —— 尚未结构化产出 |