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
- 默认 Worker 参数必须包含 `--sandbox`。
- `-AllowWindowsHostCommands` 只能在 Windows 接受；它只允许省略 `--sandbox`，不得写权限文件或附加任何跳过权限参数。
- Host 模式必须读取实际 CLI 设置并在创建 run 前拒绝 `command(*)`、等效全命令正则 `command(.*)`、`unsandboxed(...)`、`escalate_admin(...)`、`toolPermission: always-proceed` 或完全没有窄范围 `command(...)` allow 规则的配置。
- Windows Worker 契约与 allow 规则必须使用 CLI 实际申请的精确 PowerShell 命令形式；Runner 不自动修改设置，也不通过正则扩展路径或命令权限。
- 计划校验器必须从唯一 `## Verification` 小节内恰好一个 `powershell` fenced block 提取单行命令；允许块外说明文字，拒绝多个代码块、续行、分号串联、`$env:`、`%NAME%` 和空命令，并仅添加内存派生字段 `resolved_verification_commands`。
- Host 模式在创建 run 目录前要求每条派生命令都有逐字相同的 allow 规则；缺失时抛出 `contract-command-permission-missing`，不得启动 Fake 或真实 Worker。
- Host 模式必须在聚合终态写入 `terminal_execution_mode: windows-host-explicit`；默认值为 `sandbox`。

## 输出契约

- 每个 Worker 使用唯一 handoff 目录。
- stdout、stderr 和 CLI 日志必须留在 Worker 目录，不进入聚合 JSON。
- 聚合结果只包含状态、耗时、模型、验证后的改动路径、约束更新、紧凑报告和安全诊断码。
- 权限、认证和客户端原始日志不得进入聚合结果。
- Worker Prompt 必须明确 `constraint_updates` 每项严格使用 `path`、`summary`、`reason`；`changed_files` 和 `constraint_updates` 只描述当前 run 的净变化。
- `checks` 每项必须严格包含 `command`、`exit_code`、`result`、`declared`；Runner 验证它是合同命令集合的完整子集，成功状态必须完整覆盖且退出码为 0。
- 每个 run 写独立 `change-manifest.json`；每项包含 `path`、`status`、`before_sha256`、`after_sha256`、`worker_id`、`reported`、`violation`。聚合 JSON 只包含清单相对路径和摘要。

## 复杂度

- `run_multi_antigravity.ps1` 不超过 900 行。
- `run_one_antigravity_worker.ps1` 不超过 350 行。
- 遇到新环境错误时返回阻塞诊断，不新增环境修复子系统。
- Windows Host 模式只是一条显式参数分支，不得演化成设置编辑器、权限迁移器或自动重试器。
- 不读取客户端私有 conversation/transcript 数据库来实现命令审计；当前版本只验证合同、精确权限规则和 Worker 结构化 handoff。
