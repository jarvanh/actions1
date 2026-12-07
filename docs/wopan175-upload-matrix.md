# wopan175 上传方案对比（4 主方案 + 2 外部项目）

> 测试日期：2026-12-05 ~ 2026-12-06　目标：`openlist:wopan175`（8 TiB 配额，用 26%，剩 5.7 TiB）
> 所有测试只写 `openlist:wopan175/_upload_matrix/`，结束统一 purge；源端零写入。

## 结论先行

| 排名 | 方案 | 有效吞吐 | 落盘 | 结论 |
|---|---|---|---|---|
| 🥇 | **M2 WebDAV 6 并发** | **3.9 MiB/s** | 6/6 | 当前最优，直接可用 |
| 🥈 | M4 7z 分卷 + 4 并发 | 3.6 MiB/s | 6/6 | 次优，但目标端变多卷 |
| 🥉 | M3 OpenList `/api/fs/put` | 2.7 MiB/s | 1/1 | 原生通道，无额外依赖 |
| 4 | M6 WebDAV 强化重试 | 2.6 MiB/s | 1/1 | 抗抖动，吞吐不涨 |
| 5 | M1 WebDAV 单流 | 2.1 MiB/s | 1/1 | 基线 |
| — | M5 ffmpeg 分段 | — | 步骤失败 | runner 上不可用 |
| — | **IPan** | 待实测 | 容器 healthy | 需短信验证码绑定 |
| — | **tpbackup** | 待实测 | 容器 healthy | 需 refresh_token |

## 4 个主方案实测（512 MiB 样本）

| 方案 | 通道 | 命令要点 | 结果 | 耗时 | 吞吐 |
|---|---|---|---|---|---|
| M1 | rclone → WebDAV | `rclone copyto f1.bin` | rc=0 | 241 s | 2.1 MiB/s |
| M2 | rclone → WebDAV 6 并发 | `rclone copy --transfers 6` | 6/6 落盘 | 785 s | **3.9 MiB/s** |
| M3 | OpenList 原生 | `PUT /api/fs/put` + `File-Path` | `{"code":200,"message":"success"}` | 193 s | 2.7 MiB/s |
| M4 | 7z 分卷 100 MiB×6 | `7z -v100m` + `--transfers 4` | 6/6 落盘 | 144 s | 3.6 MiB/s |
| M5 | ffmpeg 分段 | `-f segment -segment_time 10` | **步骤失败，无 RESULT 行** | — | — |
| M6 | WebDAV 强化重试 | `--retries 5 --low-level-retries 10` | rc=0 | 196 s | 2.6 MiB/s |

### 关键读数

- **并发是唯一有效杠杆**：单流 2.1 → 6 并发 3.9 MiB/s，接近翻倍；再加并发在生产环境会触发 500（历史证据：6×2=12 流时 606 个文件撞 `unchunked simple update failed: 500`）。
- **分卷不是提速手段**：M4 的 3.6 MiB/s 来自「6 个小文件并发」，不是来自切分本身；切分只解决单文件过大撞 500 的问题。
- **原生 API 与 WebDAV 同量级**：M3 2.7 vs M1 2.1，差距在噪声范围内；原生 API 的价值是能拿到明确 `code`，便于判定「空间已满 / 鉴权失败」。
- **M5 不可用**：ffmpeg 步骤在 runner 上失败且被 `continue-on-error` 吞掉，没有产出 RESULT 行——这说明「视频分段」方案需要先把 ffmpeg 依赖装进 workflow 才能评估。

## 2 个外部项目：启动级验证已通过

### flik6/IPan（Go + Vue，单容器）

```
镜像   ghcr.io/flik6/ipan:latest          ✅ 存在
启动   docker run -p 18081:8080           ✅ Up (healthy)
接口   GET /api/setup/status              {"initialized":false,"version":"master"}
       GET /                               http=200
       POST /api/upload/init               http=401（端点存在，需登录）
       PROPFIND /dav/                      http=404（未绑定云盘时关闭）
```

**它的价值**：WebDAV `PUT` 由 iPan 按 **8 MB 分片**转发到联通官方 `upload2C` 接口——这正是 OpenList wopan 驱动做不到的事（rclone webdav 无 chunk 选项，只能整包 PUT，大文件必撞 500）。

**前置条件**：手机号 + 短信验证码绑定云盘（人工一步）。

### mingyangbest/tpbackup（备份管理台，MIT）

```
镜像   ghcr.io/mingyangbest/tpbackup:latest   ✅ 存在
启动   docker run -p 18088:8088               ✅ Up (healthy)
接口   GET /                                  http=200
       GET /api/token  -u admin:***           {"updated":null,"has_refresh":false}
```

**它的价值**：不是上传通道，是**校验型备份**——「扫描 → 比对云端 → 增量上传 → 逐文件复核 → 记日志」，还带恢复演练。适合回答「传上去的东西拿不拿得回来」。

**前置条件**：用 AList 令牌工具取 `refresh_token`（短信/扫码/账密三选一），必须拿到 refresh_token，否则 7 天后凭证断掉。

## 推荐落地路径

1. **立刻可用（无需人工）**：把同步并发从 2 提到 **6**，配合 pair_parallel 覆盖 4 后端。历史 500 爆发是 12 流（6×2），6 流是探针验证过的安全档。
2. **解决大文件 500**：接 **IPan** 作为 wopan 的上传前置——它的 8 MB 分片是官方接口，不是 WebDAV 整包。只需一次短信登录。
3. **要「可校验」**：并挂 **tpbackup** 做旁路校验，不参与主同步链路。

## 待人工项

| 项 | 需要什么 | 拿到后我做什么 |
|---|---|---|
| IPan 绑定云盘 | 手机号 + 一条短信验证码 | 绑定后跑同一套 512 MiB 对比测试，直接和 M2 的 3.9 MiB/s 比 |
| tpbackup 令牌 | `access_token` + `refresh_token` | 建任务跑一次「试运行 + 立即备份」，验证逐文件校验结论 |