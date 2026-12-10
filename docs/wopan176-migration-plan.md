# wopan176 盘满：迁移方案（2026-12-05）

## 证据（联通云盘官方 API 直查，非推断）

用 OpenList `data.db` 中 token 复刻 wopan-sdk-go 的 `QueryCloudUsageInfo`：

| 挂载 | 配额 | 已用 | 使用率 |
|---|---|---|---|
| **wopan176** | 8 TiB (8,796,093,022,208 B) | **8 TiB (8,796,093,022,339 B)** | **100.00%（满）** |
| wopan175 | 8 TiB | 2.31 TiB (2,314,948,273,816 B) | 26.3%（剩 5.7 TiB） |

`/api/fs/put` 实测返回：`{"code":500,"message":"partIndex: 1, failed to upload2C with code: 2001, msg: 空间已满"}`。
存储状态 `status=work`、登录态正常 ⇒ **排除凭据问题，确认是容量耗尽**。
wopan176Crypt 是 wopan176 的 Crypt 派生 ⇒ 底层满则 7 对全部写不进去。

## 方案 A（推荐）：把 7 对迁到 wopan175 的剩余空间

- 新目标：`openlist:wopan175/wopan176Crypt/{backup,0,1,2,3,4,5}`（独立子目录，不与现有 wopan175 数据冲突）；
- 容量：wopan175 剩 5.7 TiB，足够装下 wopan176Crypt 的约 3.6 TiB 缺口；
- 改动点：`SYNC_TASK_REGISTRY` 里 7 行的 dest（仅此），任务名/task key 保持不变；
- marker 按新 `dest_path` 重建（旧 marker 保留在状态目录，不删）；源端只读不变；
- 需要测试：校验 7 行 dest 字符串 + 不误改其他 9 行；提交前跑全量回归。

## 方案 B：清理 wopan176 腾空间

- 8 TiB 全满，要清出 3.6 TiB 需删除大量目标端文件；
- 现有清理工具只删「目标端有、源端无」的孤儿，8 TiB 中大部分是**源端仍存在的正常文件**，清不掉；
- 除非用户授权「删目标端任意文件」，否则此路不通。

## 方案 C：扩容（用户侧）

- 联通云盘升级到更大容量，或清除云端旧文件腾出 ≥3.6 TiB。

## 现状

- 已暂停派发新的写目标端 run（避免每轮 5h 零产出）；
- 当前 run 47507124212 若仍卡在 wopan176Crypt，将在收尾后不再接力到该盘。