# 重构资产基线

## 1. 单 Worker 资产

- 仓库：`low-token-orchestrator`
- Git 提交：`e459f47`
- 远端与本地：检查时一致
- 可复用能力：一个任务契约、一个真实 `agy` 进程、阻塞等待、心跳、超时、stdout/stderr 隔离、结果与报告校验、单一终态 JSON。
- 不复用内容：`--dangerously-skip-permissions`。多 Worker Skill 保持 fail-closed，不自动绕过或修改权限。

## 2. 多 Worker 资产

- 仓库：`multi-antigravity-orchestrator`
- Git 提交：`088446e`
- 远端与本地：检查时一致
- 可复用能力：schema-v3 计划、`PROJECT.json`、根/模块约束链、模块所有权、Worker DAG、写入范围、独立 handoff 和聚合报告。
- 需要调整：删除后台执行路径；把单 Worker 进程管理从主 Runner 中抽离；长任务改为单一阻塞句柄。

## 3. 当前实验版问题

当前工作版不是新架构基线，只保留为失败证据。与 Git 多 Worker 基线相比：

- 主 Runner 从约 715 行增长到约 1570 行。
- 参数从 10 个增长到 15 个，函数从 4 个增长到 12 个。
- 同时承担 schema 迁移、权限预检、Project 绑定、Hook、UTF-8 Hook 桥接、grep 注入、Supervisor 测试、Job Object、后台兼容和多套清理。
- 环境权限问题被误判成 Skill 必须自动修复的问题，造成每次修复引入新的故障面。
- Harness 持续追加故障细节，但没有限制实现复杂度，也没有强制局部约束先更新。

## 4. 重构选型

新版本采用“Git 多 Worker 基线的治理与 DAG + Git 单 Worker 基线的阻塞执行模型”。权限和认证仍由 Antigravity 外部配置负责；Skill 只报告阻塞，不接管配置。

