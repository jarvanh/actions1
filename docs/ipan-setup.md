# IPan 接入指南（联通云盘第二上传通道）

## 为什么需要它

当前链路 rclone → OpenList WebDAV → 联通云盘 的实测上限：单后端 4–5 MiB/s，且生产只能安全跑 2 路 PUT
（6 路 / 4 路都会在跨目录 mkdir 竞争下把后端打到全拒熔断）。剩余约 3.6–5.4 TiB ⇒ 需要 10–15 天。

IPan（https://github.com/flik6/IPan）是联通云盘专用网关：Go 后端直连官方 API，自带
/api/upload/init + /api/upload/part 的 8MB 分片上传、流式上传与 Range 断点续传，并暴露 WebDAV /dav/。
把 rclone 的目标从 OpenList 换成 IPan，即可绕开 OpenList wopan 驱动的整包 PUT 限制。

## 一次性步骤（需要你操作，约 2 分钟）

1. 在任意常开机器（NAS / VPS / 本机 Docker）上建 docker-compose.yml：

```yaml
services:
  ipan:
    image: ghcr.io/flik6/ipan:latest
    container_name: ipan
    restart: unless-stopped
    ports:
      - "8080:8080"
    volumes:
      - ipan-data:/app/data
volumes:
  ipan-data:
```

2. docker compose up -d，打开 http://<host>:8080；
3. 首次访问设置访问密码；
4. 进入后台 → 绑定云盘：填手机号 → 收短信验证码 → 绑定（令牌每 2 天自动刷新）；
5. 在后台开启 WebDAV，记下：地址（http://<host>:8080/dav/）、用户名、密码。

## 我这边要做的（拿到地址后）

1. 在本机 rclone 配置里新增 ipan: remote（webdav 类型，vendor=other）；
2. 用 rclone lsd ipan: 验证可读写；
3. 把 SYNC_TASK_REGISTRY 里 wopan176Crypt / wopan175 的目标端临时指向 ipan（或先用一个 pair 做 A/B 对比）；
4. 用同一批 3.4 GiB 文件对比：OpenList WebDAV（500 + 2 路限速） vs IPan WebDAV（是否分片、速率、500 数量）；
5. 若 IPan 明显更快且稳定，则把 wopan 两后端的 13 对切到 IPan，OpenList 退为备份通道。

## 注意

- IPan 的 WebDAV 是它自己的实现，路径语义与 OpenList 略有差异，切换前我会先在临时目录做一次 1 GiB 往返测试；
- 源端（onedrive）全程只读，迁移只在目标端发生；
- 若你不想动 IPan，也可以只提供一次 tpbackup 的 token，它适合做「上传后逐文件校验」，但不做挂载。