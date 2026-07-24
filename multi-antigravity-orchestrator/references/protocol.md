# 运行协议

## 1. 计划

只接受 schema version 3。计划顶层字段严格为：`schema_version`、`task_slug`、`max_concurrency`、`project_manifest`、`workers`。

Worker 字段严格为：`id`、`cli`、`role`、`task_path`、`model`、`depends_on`、`write_scope`、`module_ids`、`timeout_minutes`。

限制：1–8 个 Worker，最大并发 1–3，只允许 `cli: antigravity`，依赖图无环，所有 Worker 写入范围互不重叠。Acceptor 必须覆盖全部 Implementer；它可写独立登记的验收模块，但不得拥有实现模块的写入根。

## 2. Worker handoff

每个 Worker 写入自己的 run 目录：

- `result.json`：不超过 12 KiB，字段严格为 `status`、`changed_files`、`checks`、`risks`、`constraint_candidates`、`constraint_updates`、`token_usage`。
- `report.md`：1–4 KiB，标题包含 `Outcome`、`Deliverables`、`Checks`、`Risks`、`Constraint Candidates`、`Constraint Updates`、`Token Usage`。

`status` 归一化为 `success`、`partial` 或 `blocked`。`changed_files` 只允许项目相对路径且必须位于 Worker 的 `write_scope`。

`constraint_updates` 每项包含 `path`、`summary`、`reason`。路径必须属于派生约束链、位于写入范围，并出现在 `changed_files`。

`token_usage` 包含 `input_tokens`、`cached_input_tokens`、`output_tokens`、`reasoning_output_tokens`、`total_tokens`、`source`。只有客户端权威值使用 `source: client`；否则数值为 `null` 且 `source: unavailable`。

## 3. 调度和等待

- 只启动依赖全部成功的 Worker。
- 无依赖且写入范围不重叠的 Worker 可并发。
- 失败、阻塞、部分完成或超时会令依赖 Worker 变为 `skipped-dependency`。
- Supervisor 通过 `run_one_antigravity_worker.ps1` 启动每个 Worker，隔离 stdout、stderr、CLI 日志、心跳与终态信号。
- Codex 只等待主 Runner 的原始阻塞句柄，不读取运行中心跳和日志。

### Windows 终端执行策略

- 默认使用 `--sandbox`。
- 只有默认沙箱已产生可复现 `escalate_admin()` 阻塞且用户明确授权时，调用者才传入 `-AllowWindowsHostCommands`。
- Host 模式只省略 `--sandbox`，仍使用 `--mode accept-edits`、工作区文件权限、模块写入范围和产品审计；Skill 不写入权限配置。
- 启动前拒绝 `command(*)`、等效全命令正则 `command(.*)`、任何 `unsandboxed(...)`、任何 `escalate_admin(...)`、`toolPermission: always-proceed` 和没有窄范围 `command(...)` allow 规则的配置。
- Worker 只执行契约逐字列出的验证命令。Windows 契约与权限规则统一使用 CLI 实际申请的 PowerShell 形式，例如 `.\venv\Scripts\python.exe`；不得假设 `/` 与 `\` 会自动等价。需要其他命令时返回阻塞，不扩大权限。

## 4. 聚合终态

聚合 JSON 至少包含：schema、event、`result_status`、task、run ID/目录、计划与项目清单哈希、耗时、`terminal_execution_mode`、请求/实际并发、产品审计、Worker 状态计数、Token 汇总和逐 Worker 紧凑报告。

产品审计比较 `PROJECT.json` 的 `allowed_roots` 在运行前后的净变化。未被有效 Worker handoff 报告的净变化会阻塞聚合成功。

不得嵌入原始 prompt、stdout/stderr、认证日志、权限日志、凭据、邮箱、账号或 Project ID。

## 5. 外部阻塞

认证失败、模型不可用或 Headless 权限不足属于外部环境阻塞。Runner 终止当前 run 并给出安全诊断；Skill 不修改权限、认证或 Project 配置，不使用权限绕过，也不自动重试。
