# OpenList WoPan 并发上传改造

## 内容

- `.sdk-wopan/upload.go`: 16MB 分片、6 worker 并发、独立重试、文件名校验、可选 quickTransfer。
- `.sdk-wopan/quick_transfer.go`: 联通 quickTransfer 秒传接口。
- `drivers/wopan/driver.go`: `Put()` 先用 `CacheFullAndWriter` 将顺序流物化成 `model.File`，再用 `io.NewSectionReader` 提供并发安全的分片读取。
- `drivers/wopan/types.go`: 适配新版 SDK `[]*wopan.File`。
- `go.mod`: 本地 replace 到 `.sdk-wopan`。

## 验证

- `go build ./drivers/wopan/`：通过。
- `go vet ./drivers/wopan/`：通过。
- 静态 OpenList 二进制构建：通过。
- 本地容器 + OpenList 原生 `PUT /api/fs/put`：1MB 与 2MB 单片成功；16MB 成功；17MB 双片成功；32MB 双片最终成功并读回 **33554432 bytes**，耗时约 **44s**。
- 端到端测试目录、文件与本地容器已全部清理。

## 生产部署

当前只完成本地源码、静态二进制和镜像验证，未替换生产 OpenList 容器，也未改 workflow。生产部署需要先把镜像发布到持久镜像仓库，再让 workflow 使用该镜像；生产端改动前需单独确认。
