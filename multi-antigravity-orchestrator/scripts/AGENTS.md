# scripts 运行时代码约束

## 设计原则

- 主 Runner 只负责编排，不重复实现单 Worker 的进程管理。
- 所有 Worker 必须通过 `run_one_antigravity_worker.ps1` 启动。
- 进程等待必须阻塞在原始句柄；不得使用后台任务或状态文件轮询替代。
- 仅支持 schema version 3 和 `cli: antigravity`。
- 无依赖且写入范围不重叠的 Worker 才能并发，最大并发数为 3。

## 安全边界

- 禁止 `--dangerously-skip-permissions`。
- 禁止修改 Antigravity 全局/Project 权限、认证文件和 Project 配置。
- 禁止自动创建 Antigravity Project。
- 禁止生成或覆盖项目 `.agents/hooks.json`。
- 禁止从计划文件读取任意可执行命令。
- 只把用户显式提供的 Project ID 传给 `--project`，不得写入终态报告。

## 输出契约

- 每个 Worker 使用唯一 handoff 目录。
- stdout、stderr 和 CLI 日志必须留在 Worker 目录，不进入聚合 JSON。
- 聚合结果只包含状态、耗时、模型、验证后的改动路径、约束更新、紧凑报告和安全诊断码。
- 权限、认证和客户端原始日志不得进入聚合结果。

## 复杂度

- `run_multi_antigravity.ps1` 不超过 900 行。
- `run_one_antigravity_worker.ps1` 不超过 350 行。
- 遇到新环境错误时返回阻塞诊断，不新增环境修复子系统。

