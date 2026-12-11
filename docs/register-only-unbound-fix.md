# 仅注册路径 unbound variable 回归（2026-12-10）

## 现象
run 48278553901 / 48281326712 / 48283701849 / 48285981743 全部在 step 22「任务预览与全量同步」失败：

```
注册进度: 1/16 onedrive:3 → openlist:wopan175/3
/tmp/task_engine.sh: line 2408: TASK_PREVIEW_ONLY: unbound variable
##[error]Process completed with exit code 1.
```

四个 run 都没进入文件复制；日志里没有 `Failed to copy`，也没有真实 409。
这批失败与 wopan 上传后端无关。

## 根因
`openlist.yml` 默认 `skip_preview=true`，走 `TASK_REGISTER_ONLY=1 run_all_tasks`，
不设置 `TASK_PREVIEW_ONLY`。`task_engine.sh:2408` 在 `set -u` 下直接读取
`$TASK_PREVIEW_ONLY`，未绑定即致命。

## 修复
只把该处改为 `${TASK_PREVIEW_ONLY:-}`：

```bash
if [ "$current_depth" -eq 0 ] && { [ -n "${TASK_PREVIEW_ONLY:-}" ] || [ "${TASK_REGISTER_ONLY:-0}" = "1" ]; }; then
```

与同文件 1265 行的写法一致，不改变预览、仅注册、正式同步三种路径的语义。

## 验证
新增 `test_register_only_unbound.sh`：静态断言 + `set -u` 下裸变量/默认值行为对照，3/3 PASS。
