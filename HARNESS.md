# 多 Antigravity 编排 Skill 重构约束

## 1. 目标

本仓库只解决一件事：由 Codex 负责任务拆分和最终判断，由一个阻塞式 PowerShell Supervisor 按依赖关系启动多个真实 Antigravity CLI Worker，并在全部 Worker 终止后返回一份紧凑汇总。

重构优先级依次为：可运行、可理解、可维护、可扩展。不得为了覆盖单次故障而继续向主 Runner 叠加特殊分支。

## 2. 已验证资产基线

重构必须优先复用下列 Git 资产，不得从当前实验代码继续打补丁：

1. 单 Worker 基线：`low-token-orchestrator` 的 Git 提交 `e459f47`。
   - 复用其“一个任务契约、一个 Worker、一个阻塞句柄、一个终态 JSON”的运行模型。
   - 重点参考 `run_antigravity_with_heartbeat.ps1`、`run_worker_with_heartbeat.ps1` 和 `orchestration_guard.ps1`。
   - 不直接继承其中的 `--dangerously-skip-permissions` 行为。
2. 多 Worker 基线：本仓库 Git 提交 `088446e`。
   - 复用其 schema-v3 `PROJECT.json`、模块约束链、Worker DAG、写入范围校验和聚合报告。
   - 以该提交为实现起点，而不是以当前工作区的 v4/v5 实验实现为起点。
3. 当前提交之后的实验代码只作为失败证据保留在 `docs/iteration-history.md`，不得继续作为架构基础。

资产位置、选用理由和弃用理由统一记录在 `docs/asset-baseline.md`。该文档只记录事实，不定义新约束。

## 3. 约束先行门禁

任何功能、协议或文件布局变更都必须按以下顺序执行：

1. 先修改本 Harness，写清目标、边界、文件归属和验收方式。
2. 再修改对应目录的 `AGENTS.md`，形成可被后续 Agent 直接读取的局部约束。
3. 如需补充背景证据，再更新 `docs/asset-baseline.md` 或 `docs/iteration-history.md`。
4. 最后才允许修改脚本、Skill 文档和测试。
5. 代码实现若无法对应到 Harness 或局部 `AGENTS.md` 中的一条约束，视为无效改动，应删除而不是补文档解释。

发现新故障时，先判断它属于：契约错误、环境阻塞、Worker 失败、Supervisor 缺陷或验收失败。只有 Supervisor 缺陷才能修改 Skill 代码；环境阻塞不得演化成自动修改用户全局配置的功能。

## 4. 约束文件层级

仓库采用以下约束链，后一级只能细化，不能削弱前一级：

```text
HARNESS.md                                      # 仓库主约束
multi-antigravity-orchestrator/AGENTS.md        # Skill 包约束
multi-antigravity-orchestrator/scripts/AGENTS.md# 运行时代码约束
multi-antigravity-orchestrator/tests/AGENTS.md  # 测试约束
```

面向使用者和维护者的约束文档优先使用中文；命令、字段名、诊断码和外部协议名称保留英文。

## 5. 目标文件布局

```text
multi-antigravity-orchestrator-repo/
  HARNESS.md
  docs/
    asset-baseline.md
    iteration-history.md
  multi-antigravity-orchestrator/
    AGENTS.md
    SKILL.md
    agents/openai.yaml
    assets/
      project-AGENTS.md
      module-AGENTS.md
    references/
      project-governance.md
      protocol.md
    scripts/
      AGENTS.md
      initialize_multi_project.ps1
      validate_multi_plan.ps1
      run_one_antigravity_worker.ps1
      run_multi_antigravity.ps1
    tests/
      AGENTS.md
      fake_agy.ps1
      run_multi_tests.ps1
      run_worker_tests.ps1
```

下列实验资产从目标版本删除，不再兼容：后台启动/查询脚本、Hook 注入器、权限文件修改器、grep 运行时注入器、独立 Job Wrapper、v1/v2/v4/v5 迁移测试和按历史故障拆分的测试脚本。

## 6. 简化后的运行模型

### 6.1 Codex 职责

- 检查根 `AGENTS.md`、模块 `AGENTS.md` 和 `.codex/orchestration/PROJECT.json`。
- 写一个 schema-v3 `PLAN.json` 和每个 Worker 的独立 Markdown 契约。
- 保持一次 `run_multi_antigravity.ps1` 阻塞调用及其原生等待句柄直到终态。
- 根据聚合 `result_status` 决定完成、定向重试或报告外部阻塞。
- 聚合成功后只读取 Worker handoff、`change-manifest.json` 和实际变更差异；只有三者或根质量门互相矛盾时才展开读取完整文件。根质量门由 Codex 统一执行一次。

### 6.2 Supervisor 职责

- 只做计划校验、依赖调度、单 Worker 启停、超时、handoff 校验、范围审计和结果聚合。
- 每个 Worker 都通过同一个 `run_one_antigravity_worker.ps1` 启动，不在主 Runner 中重复实现进程、心跳和输出重定向。
- 无依赖且写入范围不重叠的 Worker 可并发，最大并发数为 3。
- Acceptor 必须等待所有被覆盖的 Implementer 成功后才能启动。它可以写入一个独立登记且不与实现模块重叠的验收模块，但不得修改或修复 Implementer 所有的产品代码。
- 每次运行使用唯一 run ID 和独立 handoff 目录，不读取旧 run 的结果。
- Windows Host 模式必须在创建 run 目录前逐条比对 Worker 合同命令与精确 `command(...)` allow 规则；任何缺失都禁止启动 Worker。
- 运行结束后写独立 `change-manifest.json`，记录每个产品改动的状态、前后哈希、报告 Worker 和违规原因；聚合终态只保留摘要与清单路径。

### 6.3 Worker 职责

- 读取根约束、所属模块约束和自己的任务契约。
- 只修改声明的 `write_scope`。
- 自行运行契约中要求的测试和可视化检查。
- Worker 契约必须含唯一 `## Verification` 标题；该小节内必须恰好有一个 `powershell` fenced block，允许代码块外存在说明文字。每个代码块非空行是一条完整命令；禁止续行、分号串联和动态环境变量。
- 写入独立 `result.json` 与 `report.md` 后退出。
- Supervisor Prompt 必须逐字段说明 `constraint_updates` 的对象键为 `path`、`summary`、`reason`，并强调 `changed_files` 与 `constraint_updates` 只报告当前 run 实际发生的净变化，不得重复报告旧 run 已存在的文件。
- `checks` 必须是对象数组，每项严格包含 `command`、`exit_code`、`result`、`declared`；成功 Worker 必须覆盖合同中全部验证命令，且不得报告合同外命令。

## 7. 唯一计划协议

新版本只支持 schema version 3，不再在一个 Runner 中兼容五代协议。

`PLAN.json` 只包含：

- `schema_version`
- `task_slug`
- `max_concurrency`
- `project_manifest`
- `workers`

每个 Worker 只包含：

- `id`
- `cli`
- `role`
- `task_path`
- `model`
- `depends_on`
- `write_scope`
- `module_ids`
- `timeout_minutes`

禁止加入 `required_command_permissions`、`supervisor_checks`、Hook 策略或任意可执行命令字段。确定性测试只写在 Worker Markdown 契约的固定 `Verification` 代码块和项目根 `AGENTS.md` 中，由 Worker 执行。计划校验器只把命令解析为内存中的 `resolved_verification_commands` 用于预检和 handoff 审计，Runner 永不执行解析出的命令。

## 8. 项目长期维护

- 根 `AGENTS.md` 保存全项目目标、禁止修改项、跨模块接口和最终质量门。
- 每个模块必须有自己的 `AGENTS.md`，保存模块所有权、公开接口、命名约定、测试入口和长期不变量。
- `.codex/orchestration/PROJECT.json` 只登记允许根目录、模块 ID、模块写入根和约束链。
- Worker 可以修改自己模块内的 `AGENTS.md`，但必须在 handoff 中报告；不得修改根约束和其他模块约束。
- 下一次迭代必须先读取既有约束，再更新约束，再修改模块代码。
- 工程文件按模块归位；运行产物只进入 `.codex/orchestration/<task>/runs/<run-id>/`，不得散落在项目根目录。

## 9. 权限和安全边界

- 只调用用户真实的 `agy`，不得用 Codex 内部子 Agent、GUI 自动化或模拟 Worker 替代真实验收。
- 禁止使用 `--dangerously-skip-permissions`。
- Skill 不得自动修改全局权限、Project 权限、认证文件或 Antigravity Project 配置，不得自动创建 Project。
- Runner 默认使用 Antigravity 官方参数 `--sandbox`、`--mode accept-edits`、`--add-dir`，以及用户显式提供时的 `--project`。
- Windows 上若真实 CLI 已反复证明 `--sandbox` 只能通过 `escalate_admin()` 继续，且用户明确授权修改执行策略，调用者可显式传入 `-AllowWindowsHostCommands`。该模式只省略 `--sandbox`，不得自动修改任何权限配置。
- Windows Host 模式启动前必须读取实际 Antigravity CLI 设置并 fail-closed：拒绝 `command(*)`、等效全命令正则 `command(.*)`、任何 `unsandboxed(...)`、任何 `escalate_admin(...)` 和 `toolPermission: always-proceed`；至少存在一个窄范围 `command(...)` allow 规则。
- Host 预检必须要求每条 `resolved_verification_commands` 都有逐字相同的 `command(<exact text>)` allow 规则；路径分隔符、参数顺序、空格和引号均不得自动归一化。缺失时使用 `contract-command-permission-missing` 诊断并在创建 run 目录前停止。
- Windows Host 模式下 Worker 只能执行任务契约中逐字列出的验证命令。Windows 契约和权限规则统一采用 CLI 实际申请的 PowerShell 形式（例如 `.\venv\Scripts\python.exe`），不得依赖 `/` 与 `\` 自动等价，也不得引入命令正则来掩盖不一致。
- Host 权限失败的真实回归必须记录“契约命令、Worker 实际命令、未命中的规则”三项证据；确认只是路径分隔符差异后，先把契约与精确 allow 规则统一，再启动新 run，不得用猜测增加通用 shell 权限。
- Headless 权限不足属于外部环境阻塞：安全终止、返回紧凑诊断，不自动重试，不把它改造成新的权限子系统。
- 不向终态 JSON 写入凭据、账号、邮箱、Project ID、原始认证日志或原始权限日志。

## 10. 长任务规则

- 长任务与短任务使用同一个阻塞 Runner。
- Codex 只能等待原始执行句柄，不启动后台副本，不轮询状态文件，不重连 Worker 会话。
- Supervisor 内部可写心跳供诊断，但 Codex 在 Worker 活跃期间不得读取它。
- 终态后才允许读取紧凑汇总和被点名的失败证据。

## 11. 复杂度预算

- `run_multi_antigravity.ps1` 目标不超过 900 行。
- `run_one_antigravity_worker.ps1` 目标不超过 350 行。
- 主 Runner 不实现 Hook、权限编辑、Project 发现、schema 迁移或后台生命周期。
- 主 Runner 不执行 Worker 合同命令，不读取 Antigravity 私有会话数据库，不实现进程级命令代理。
- `SKILL.md` 只保留触发条件、核心流程和引用导航，目标不超过 180 行。
- 新项目的根/模块约束使用 `assets/` 中的中文模板；PowerShell 脚本不得内嵌大段中文模板文本。
- 同一规则只在一个权威文档中定义；其他文档只引用，不复制大段内容。

超过预算时，优先删除兼容层和特殊分支；不得通过继续拆小函数来掩盖总体复杂度。

## 12. 验收标准

### 12.1 静态验收

- Skill Creator `quick_validate.py` 通过。
- 所有 PowerShell 文件语法解析通过。
- `rg` 确认无 `dangerously-skip-permissions`、后台启动、Hook 注入和权限文件写入代码。
- 源码与安装版逐文件哈希一致。

### 12.2 自动测试

- Fake Worker 验证：并发 DAG、依赖跳过、超时、唯一 run、handoff 大小、契约不可变、写入范围和约束更新。
- 非法 `constraint_updates` 键名或重复报告未在当前 run 改动的约束必须阻塞成功。
- 合同缺失/重复 Verification block、多行续写、分号串联或动态环境变量必须在计划校验阶段失败。
- Host 模式必须覆盖合同命令未授权、`/` 与 `\` 不一致、部分命令授权和安全诊断；前三种均不得创建 run 目录或启动 Worker。
- `checks` 缺字段、合同命令覆盖不全、合同外命令或成功命令非零退出码必须令 Worker 失败并跳过依赖项。
- `change-manifest.json` 必须记录 added/modified/deleted、前后 SHA-256、报告 Worker 和未报告违规；聚合终态只引用该清单。
- 单 Worker Runner 测试：阻塞等待、心跳、stdout/stderr 隔离、进程退出和缺失 handoff。
- Windows 执行策略测试：默认参数包含 `--sandbox`；显式 Host 模式省略 `--sandbox` 并写入聚合终态；Windows 精确命令规则可通过预检；`command(*)`、`command(.*)` 和其他危险权限设置必须在创建 run 前被拒绝。
- 初始化器默认 `allowed_roots` 必须与治理文档一致，只包含 `src/`、`tests/`、`docs/`；额外产品根由项目显式维护。
- 测试文件按职责归并为两套，不按历史版本或单次故障继续增加测试脚本。

### 12.3 真实验收

1. 先做一个最小真实 Worker smoke test，证明真实 `agy` 能在已配置权限的项目中写入 handoff。
2. 再做前端、后端、验收三个真实 Worker 的目标项目运行。
3. 三个 Worker 都必须返回有效 handoff，聚合为 `success`，项目质量门全部通过，无残留 Worker 进程。
4. 若真实客户端返回权限不足，结论必须是外部配置阻塞；不得继续修改 Skill 绕过权限。
5. Windows Host 模式只在默认沙箱已产生可复现 `escalate_admin()` 阻塞且用户明确授权后进行一次新 run；终态必须记录执行模式，运行后再次确认没有通配、管理员或沙箱外权限残留。
6. v1.1.0 真实前向测试必须证明：不匹配的合同命令在 Worker 启动前失败；匹配命令的真实 Worker 生成有效结构化 `checks` 和 `change-manifest.json`。

## 13. 变更与发布

- 先在源码仓库修改和验证，最后再同步到 `C:\Users\Dokupe\.codex\skills\multi-antigravity-orchestrator`。
- 安装版不得反向成为源码来源。
- 每轮结构性变更都在 `docs/iteration-history.md` 记录：上一版问题、本版约束、本版实现、测试证据和未解决项。
- 提交前检查 Git diff，只提交本次重构涉及的文件，不覆盖用户无关改动。
