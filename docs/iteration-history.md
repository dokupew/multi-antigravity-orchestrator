# Multi-Antigravity Orchestrator 迭代日志

## 文档范围

本文记录 `multi-antigravity-orchestrator` 从首次发布到当前权限契约版的功能变化、真实失败、修复依据和遗留边界。

版本号是为了说明迭代关系而补充的文档版本，不等同于现有 Git Tag。仓库目前只有一个正式提交：

- `v1.0`：提交 `088446e`，提交时间 `2026-07-23T15:20:39+08:00`，提交说明为 `Publish multi-antigravity orchestrator skill`。
- `v1.1`、`v1.1.1`、`v2.0`：均为该提交之后尚未提交的工作树迭代。

## 版本总览

| 文档版本 | 日期 | 目标 | 上一版本的主要问题 | 本版本的结果 |
|---|---|---|---|---|
| v1.0 | 2026-07-23 | 建立可维护的多 Agent 编排基线 | 无前版；首次真实使用暴露后台失联、并发直写和环境诊断不足 | 完成项目/模块约束、DAG、隔离交接和基础后台监督 |
| v1.1 | 2026-07-23 至 2026-07-24 | 解决长任务等待、进程失联和写入归属问题 | 后台进程不能可靠唤醒 Codex；并行直写无法可靠归因；子进程可能残留；缺少产品树审计 | 改为原句柄阻塞等待、直写串行、Job Object、grep 预检、全项目审计和安全诊断 |
| v1.1.1 | 2026-07-24 | 修复中文路径并进行真实 CLI 复测 | wrapper 按系统默认编码读取 JSON，UTF-8 项目路径被错误解码 | 修复 UTF-8 读取；真实执行到达 Antigravity，但暴露无头 `command` 权限缺失 |
| v2.0 | 2026-07-24 | 在启动前解决权限不确定性和项目绑定漂移 | `--new-project` 使授权无法复用；权限缺失只能在 worker 运行后发现；错误诊断把项目无 grants 当成根因 | 引入 schema v4 权限契约、启动前 fail-closed、稳定项目绑定和精确错误码 |

## v1.0：首次发布的可维护编排基线

### 实现的功能

1. Codex 作为统一规划者，Antigravity CLI 作为实际执行者。
2. 支持 1 至 8 个 worker，worker 具有独立的 ID、角色、模型、依赖、超时和写入范围。
3. 使用 DAG 调度依赖：只有依赖全部成功后，后继 worker 才能启动；实现 worker 失败时，验收 worker 自动跳过。
4. 建立长期维护结构：
   - 根 `AGENTS.md` 保存项目级约束和最终质量门。
   - 模块 `AGENTS.md` 保存模块责任、接口、约定和局部验证规则。
   - `.codex/orchestration/PROJECT.json` 保存模块 ID、允许写入根、模块拥有的目录和约束链。
   - `.codex/orchestration/<task>/PLAN.json` 保存一次任务的 worker 编排。
5. schema v3 自动从 `PROJECT.json` 推导项目级和模块级约束链，拒绝遗漏祖先 `AGENTS.md`、越权模块和重叠写入范围。
6. 每个 worker 使用独立运行目录，输出：
   - `result.json`：结构化状态、变更、检查、风险、约束更新和 token 使用量。
   - `report.md`：交给 Codex 的简洁验收报告。
   - 独立 Antigravity CLI 日志。
7. 对 PLAN、worker 合同和 PROJECT 清单进行哈希，拒绝 worker 在执行期间篡改编排契约。
8. 支持阻塞运行和后台运行。后台启动器记录 run ID，检查器返回 `running`、`terminal` 或 `failed` 的单次快照。
9. 提供 schema v1、v2、v3 兼容校验，以及 fake `agy` 自动化测试。

### 首次真实使用暴露的问题

真实运行 `20260723T080054211Z-6ef1d65c` 持续 64 秒：

- 后端和前端两个 worker 实际并发数为 2。
- 两个 worker 都没有生成 `result.json` 和 `report.md`，最终为 `failed`。
- 验收 worker 因依赖失败自动跳过。
- 汇总为 `0 success / 2 failed / 1 skipped`。
- worker CLI 退出码为 0，但协议交接缺失；当时汇总没有给出精确诊断码。

由此确认 v1.0 存在以下设计问题：

1. **后台失联**：PowerShell 后台启动器只能保存进程和文件状态，不能证明某个 heartbeat ID 属于当前 Codex 任务，也不能可靠自动唤醒原任务。
2. **并发直写归属不可靠**：两个 worker 同时直接修改同一工作树，即使声明写入范围不重叠，也无法严谨证明每个净变更由哪个进程产生。
3. **进程树生命周期不足**：只终止父进程不能保证 Antigravity 派生的子进程被一并结束。
4. **只校验报告，不审计事实**：worker 可以漏报文件，或者报告一个未实际生成的文件；当时缺少完整产品树前后快照。
5. **环境预检不足**：没有提前发现 Antigravity cascade search 依赖的 `grep.exe` 缺失。
6. **失败诊断不足**：缺少 result/report 时只能判失败，不能区分权限、grep、退出码和协议错误。

## v1.1：连接式等待与执行归属加固

### 本版本解决的问题

#### 1. 长任务等待改为原句柄连接

- 禁用不能证明 task-bound wakeup 的后台启动。
- `start_multi_antigravity_background.ps1` 在创建进程前直接拒绝，包括伪造 heartbeat ID 的情况。
- 短任务和长任务统一使用一次阻塞 `run_multi_antigravity.ps1` 调用。
- Codex 只能在原始 native process handle 上执行 wait/resume，不允许新开 shell、轮询状态文件或丢失句柄后重建“成功”状态。

这解决了“子 CLI 实际结束了，但 Codex 没有自动返回消息”的失联问题。代价是当前版本不再提供真正后台执行；只有宿主未来提供原子化的“创建唤醒 + 启动监督器”能力后才能重新启用。

#### 2. 直写 worker 改为串行

- PLAN 仍保留 `max_concurrency` 1 至 3，便于协议兼容。
- 只要 worker 直接写同一项目工作树，监督器就把实际并发上限固定为 1。
- 只有未来实现隔离工作区和受控合并后，才允许重新开启并行直写。

这样可以在每个 worker 前后做确定性快照，把净变更归属于唯一 worker。

#### 3. Windows Job Object 管理完整进程树

- 新增 gated wrapper：先启动等待释放信号的 wrapper，再将其绑定到 `KILL_ON_JOB_CLOSE` Job Object，最后才释放真正的 CLI。
- 正常退出、worker 超时和监督器异常都必须关闭 Job Object。
- Job 绑定或关闭无法验证时，整次运行不能返回成功。
- 新增延迟子进程测试，验证父进程退出、超时和监督器异常后不会遗留写入。

#### 4. 产品树事实审计

- 对 `PROJECT.json.allowed_roots` 覆盖的产品目录做完整哈希。
- Git 项目额外审计 tracked 和非 ignored untracked 文件。
- 非 Git 项目回退为全项目扫描，但排除 `.codex/` 和 `.git/`。
- 每个实际净变更必须满足：由且仅由一个 worker 报告、位于该 worker 写入范围、实际文件状态与报告一致。
- 只允许对运行前后都存在且哈希相同的文件作幂等报告；从未创建的“交付文件”会失败。
- 只读 acceptor 如果改变产品树，会收到 `read-only-product-mutation`。
- 无法归属的变更会收到 `scope-audit-unattributed-change`。

#### 5. 运行环境和输出隔离

- 新增 Windows `grep.exe` 解析器：优先 PATH，其次 Git 安装目录，并执行 `grep --version` 冒烟测试。
- 只把已验证 `grep.exe` 所在目录注入 worker PATH。
- CLI stdout、stderr 和 Antigravity 内部日志分别保存，监督器 stdout 只返回一个汇总 JSON。
- 新增 `result-json-missing`、`report-md-missing`、`cli-exit-nonzero`、`grep-runtime-missing`、`worker-timeout` 和 `dependency-not-successful` 等安全诊断码。
- 汇总只返回错误码，不返回原始权限或身份验证日志。

#### 6. 权限边界收紧

- 每次运行仍必须显式提供 `-AutoApproveWorkerTools`。
- 该参数只表示允许项目内 `accept-edits` 和运行目录交接文件，不代表允许终端命令、网络、MCP 或项目外文件。
- 禁止生成或执行 `--dangerously-skip-permissions`。

### 本版本引入或尚未解决的问题

1. 为尝试获得独立项目上下文，v1.1 给每个 worker 加入了 `--new-project`。这会让 Antigravity 为每次 worker 创建新项目，导致已有项目授权无法复用，并产生项目列表垃圾。
2. wrapper 使用 `Get-Content -Raw` 读取 UTF-8 launch spec，没有显式 `-Encoding UTF8`；在包含中文的项目路径上可能被系统默认编码错误解码。
3. 诊断器把日志中的 `no grants for project` 解释为 `project-permission-grants-missing`，但没有同时读取 worker stderr，因此没有发现真正的“无头 command 权限无法确认”。
4. 运行器只在 worker 失败后诊断权限，没有在启动前核对任务所需 command allow 规则。

### 验证

该阶段的 fake 回归由以下测试组成，共 37 项：

- 基础 worker、隔离、超时和清理：18 项。
- schema v2 治理：6 项。
- schema v3 PROJECT 清单和 token 统计：8 项。
- 后台 fail-closed：5 项。

## v1.1.1：Unicode 热修复与真实 CLI 复测

### 修复内容

wrapper 的 launch-spec 读取从：

```powershell
Get-Content -LiteralPath $SpecPath -Raw
```

改为：

```powershell
Get-Content -LiteralPath $SpecPath -Raw -Encoding UTF8
```

这样 worker executable、项目根、日志路径和 prompt 中的中文字符能够按写入时的 UTF-8 正确还原。

### 迭代过程中出现的发布漂移

热修复最初只改到了安装目录 `C:\Users\Dokupe\.codex\skills\multi-antigravity-orchestrator`，源码仓库仍保留旧行，因此形成了“安装版能工作、源码下次覆盖后会回归”的双真相。v2.0 已把该修复回填源码并重新完成源码/安装版哈希同步。

### 真实 CLI 复测结果

真实运行 `20260724T003433475Z-13a324ce` 持续 139 秒：

- 请求并发数为 3，实际并发数为 1，证明串行直写策略已生效。
- 后端、前端顺序启动，但都没有生成 result/report。
- 验收 worker 因依赖不成功被跳过。
- 产品审计覆盖 `docs`、`output`、`src`、`tests`，确认产品文件变更数为 0，越权数为 0。
- 汇总为 `0 success / 2 failed / 1 skipped`。
- 当时的安全诊断为 `project-permission-grants-missing`，但 worker stderr 的直接信息是：Antigravity 在无头模式请求 `command` 权限，无法交互确认，因此自动拒绝。

### 对根因的新认识

v1.1.1 证明：目录信任或项目 grants 不是唯一、也不是直接阻塞点。Antigravity CLI 1.1.5 的命令权限规则来自用户级 `~/.gemini/antigravity-cli/settings.json`；未配置的 `command` 默认需要 Ask，而 `--print` 无头运行不能弹出交互确认。

因此仅让用户“信任项目目录”并不能保证无人值守执行成功；Skill 必须在付出 worker 时间和 token 之前知道本任务需要哪些终端命令，并验证对应 allow 规则已经存在。

## v2.0：显式权限契约与稳定项目绑定

### 本版本解决的问题

#### 1. PLAN schema v4

新 PLAN 必须包含：

```json
{
  "schema_version": 4,
  "required_command_permissions": [
    "command(git status)",
    "command(npm test)"
  ]
}
```

`required_command_permissions` 是整个任务需要的最小命令前缀集合。校验器要求：

- 只能使用 `command(<literal token prefix>)`。
- 禁止 `command(*)`。
- 禁止正则元字符、shell 操作符、命令替换、重定向、引号和多行内容。
- 禁止重复规则和未知字段。
- 空数组表示规划者明确声明该任务不需要终端命令。

#### 2. 启动前权限预检

真实 CLI 启动前，监督器会：

1. 以 UTF-8 读取 `~/.gemini/antigravity-cli/settings.json`。
2. 检查每条任务声明是否精确存在于 `permissions.allow`。
3. 检查相同规则或 `command(*)` 是否被 `ask`、`deny` 覆盖。
4. 缺失或冲突时抛出 `headless-command-permission-missing`。
5. 在创建 run 目录和启动 worker 进程之前停止。

Skill 不会自动修改用户全局权限，不会扩大权限范围，也不会使用 permission bypass。需要新增权限时，由 Codex 报告缺失状态，用户在 worker 运行之外配置最小规则。

schema v1 至 v3 仍可以被校验和用于 fake 迁移回归，但真实 CLI 执行会在启动前返回 `permission-declaration-required`，防止需求未知的旧 PLAN 再次盲跑。

#### 3. 移除每 worker `--new-project`

- 默认不传项目标志，复用 CLI 的稳定 `default-cli-project`。
- 如果用户已在 Antigravity 中建立专用项目，可通过 `-AntigravityProjectId` 传入一个受格式约束的项目 ID。
- 所有 worker 复用同一个项目 ID。
- worker 的上下文隔离仍由新的 `--print` 会话、独立合同和独立 run 目录提供，而不是靠不断创建项目。

这解决了项目授权无法复用和项目列表持续堆积的问题。

#### 4. 精确诊断

- 失败诊断同时读取 `antigravity-cli.log` 和独立 `worker-stderr.log` 的尾部。
- 检测“command permission”“headless cannot prompt”“auto-denied”等安全模式后，返回 `headless-command-permission-missing`。
- `no grants for project` 仅作为客户端次要遥测，不再被解释成项目绑定失败。
- 汇总仍不回传原始日志行、账号信息或权限内容。

#### 5. Unicode 修复进入单一源码

- UTF-8 wrapper 修复正式进入源码仓库。
- 源码 Skill 的 19 个文件已同步到系统安装目录。
- 同步后逐文件 SHA-256 差异为 0，消除“安装版/源码版”分叉。

### 测试结果

源码全套 fake 回归共 46 项，全部通过：

| 测试组 | 数量 | 主要覆盖 |
|---|---:|---|
| `run_fake_worker_tests.ps1` | 18 | DAG、串行直写、超时、Job Object、产品审计、安全诊断、无遗留进程 |
| `run_v2_governance_tests.ps1` | 6 | schema v2 约束链和隔离兼容 |
| `run_v3_manifest_tests.ps1` | 8 | PROJECT 清单、模块归属、祖先约束、token 统计 |
| `run_v4_permission_tests.ps1` | 9 | 权限声明、缺失 allow、Ask 冲突、中文路径、稳定项目 ID |
| `run_background_wait_tests.ps1` | 5 | 后台启动 fail-closed、伪造 heartbeat、无权限绕过 |

额外验证：

- 所有 PowerShell 文件通过 AST 语法解析。
- Skill Creator `quick_validate.py` 验证源码版和安装版均有效。
- 安装版单独运行 v4 权限测试，9/9 通过。
- `git diff --check` 没有空白错误。
- 没有启动付费或真实 Antigravity worker。

### 当前遗留边界

1. **现有项目必须迁移 PLAN**：旧 schema v3 PLAN 不能直接用于真实 CLI，需要升级到 v4 并填写命令权限声明。
2. **用户权限仍需外部配置**：Skill 只验证、不写入 Antigravity 全局设置。
3. **尚未完成真实产品复测**：v2.0 只完成 fake 和安装一致性验证；在配置最小 command allow 规则前没有重跑真实实现任务。
4. **直写仍是串行**：前端、后端不会真正并行修改同一工作树。若需要安全并行，需要实现每 worker 隔离工作区、受控 diff 审计和范围检查合并。
5. **后台仍禁用**：在宿主没有可验证 task-bound wakeup 接口前，长任务必须保留原始阻塞句柄。
6. **权限冲突检测是保守子集**：当前能确定识别精确规则和全局 `command(*)` 冲突；更复杂的 Antigravity regex/prefix 覆盖关系不由 Skill 自行模拟。
7. **Git 状态**：v1.1 至 v2.0 尚未形成独立提交或 Tag；本文档不能替代后续正式提交、Tag 和发布记录。

## 从 v1.0/v1.1 迁移到 v2.0

1. 保留已有根和模块 `AGENTS.md`、`.codex/orchestration/PROJECT.json`。
2. 把任务 PLAN 的 `schema_version` 改为 4。
3. 增加 `required_command_permissions`，从 worker 合同和质量门提取最小的字面命令前缀。
4. 在 Antigravity 交互环境或用户明确控制的设置流程中配置对应 allow 规则；不要使用 `command(*)`。
5. 默认不提供项目参数；只有已有专用 Antigravity 项目时才传 `-AntigravityProjectId`。
6. 使用一次阻塞 runner 调用，并始终等待原始 native handle。
7. 只有聚合结果成功后，Codex 才运行根和模块 `AGENTS.md` 规定的确定性质量门。

## 真实证据索引

- 首次并发失败：`C:\Users\Dokupe\Desktop\秋招\coding\coding wb\.codex\orchestration\modular-foundation-20260723\runs\20260723T080054211Z-6ef1d65c\multi-signal.json`
- 串行、产品审计和权限失败：`C:\Users\Dokupe\Desktop\秋招\coding\coding wb\.codex\orchestration\modular-foundation-20260723\runs\20260724T003433475Z-13a324ce\multi-signal.json`
- 当前治理规范：`HARNESS.md`
- 当前执行协议：`multi-antigravity-orchestrator/references/protocol.md`
- 当前运行器：`multi-antigravity-orchestrator/scripts/run_multi_antigravity.ps1`
- 当前 v4 测试：`multi-antigravity-orchestrator/tests/run_v4_permission_tests.ps1`

---

# v3-rebuild：回到可用资产的大重构（2026-07-24）

## 重构原因

v2.0 之后继续迭代出的实验版把环境问题逐次吸收到 Skill 内部，最终形成了“发现一个错误、增加一套机制”的补丁链。主 Runner 从 Git 基线约 715 行增长到约 1570 行，函数从 4 个增长到 12 个，参数从 10 个增长到 15 个。

实验版同时承担：schema v1–v5 兼容、命令权限声明、Project 发现、Project 创建、临时权限设想、`.agents/hooks.json` 注入、Hook UTF-8 桥接、Windows 短路径、grep 运行时注入、Supervisor 代跑测试、Job Object、后台兼容和多套清理。任何一层出错都会被下一层误诊，约束文档也变成历史补丁说明，失去架构门禁作用。

用户指出核心问题后，本轮停止继续修补实验 Runner，改为先重写 Harness，再按 Git 已验证资产重建。

## 采用的资产

### 单 Worker 基线

- 仓库：`low-token-orchestrator`
- 提交：`e459f47`
- 采用：一个任务契约、一个真实 `agy`、一个阻塞句柄、心跳、超时、日志隔离和一个终态 JSON。
- 不采用：`--dangerously-skip-permissions`。

### 多 Worker 基线

- 仓库：`multi-antigravity-orchestrator`
- 提交：`088446e`
- 采用：schema-v3 `PROJECT.json`、根/模块约束链、模块所有权、Worker DAG、独立 handoff、并发和聚合报告。
- 调整：移除后台执行；把单 Worker 进程生命周期从主 Runner 中抽离。

本地和远端 main 在检查时分别与上述提交一致。详细资产表见 `docs/asset-baseline.md`。

## 约束先行改革

本轮第一项写操作是重写中文 `HARNESS.md`，不是修改脚本。新 Harness 增加了：

1. Git 资产基线和弃用边界。
2. “先 Harness、再局部 AGENTS、最后代码”的强制顺序。
3. Skill、scripts、tests 三层独立 `AGENTS.md`。
4. 单一 schema-v3，不再维护五代协议。
5. 禁止后台、Hook、权限文件修改、Project 自动发现/创建和权限绕过。
6. 主 Runner 900 行、单 Worker Runner 350 行、SKILL 180 行的复杂度预算。
7. 中文根/模块约束模板资产。

当目标项目显示 Acceptor 需要编写 `tests/acceptance/` 时，也先修改 Harness、SKILL 和协议，明确“Acceptor 可写独立验收模块但不得修复实现模块”，随后才放宽校验器。

## 本版本实现

### 1. 单一 schema-v3 校验器

`validate_multi_plan.ps1` 只接受 schema version 3，严格校验：

- `PLAN.json` 和 Worker 的精确字段。
- `PROJECT.json`、`allowed_roots`、根约束和模块约束。
- 模块写入根与 Worker 写入范围归属。
- 依赖图、循环依赖、重复依赖和 Acceptor 覆盖。
- Worker 合同路径、大小、模型、超时和真实 `cli: antigravity`。

不再接受 `required_command_permissions`、`supervisor_checks`、Hook 策略或计划内可执行命令。

### 2. 独立单 Worker Runner

新增 `run_one_antigravity_worker.ps1`：

- 通过 UTF-8 `launch-spec.json` 接收参数，避免中文/空格路径的命令行拼接问题。
- 启动一个真实 CLI，阻塞等待，写 Worker 心跳和终态信号。
- 隔离 stdout、stderr 与 CLI 日志。
- 超时后终止 Worker 进程树。
- 不修改权限、Project 或 Hook。

### 3. 简化主 Runner

`run_multi_antigravity.ps1` 回到 Git 多 Worker 基线，并改为：

- 只做计划预检、模型预检、DAG 调度、handoff 校验、约束更新、Token 汇总和产品审计。
- 每个 Worker 都通过统一单 Worker Runner 启动。
- 无依赖且写入范围不重叠的 Worker 最多 3 个并发。
- Acceptor 等依赖成功后启动。
- 比较 `allowed_roots` 运行前后的净变化；未被有效 handoff 报告的变化阻塞聚合成功。
- 从 stderr 只提取安全诊断码，例如 `external-permission-blocked`，不回传原始日志。

### 4. 删除实验机制

源码和安装版均删除：

- 后台启动/查询脚本与后台说明。
- Antigravity Hook 注入器。
- grep 运行时注入器。
- 独立 Job Wrapper。
- v1/v2/v4/v5 和背景等待测试。
- 按单次线上错误不断增加的回归脚本。

测试归并为 `run_worker_tests.ps1` 和 `run_multi_tests.ps1`。

### 5. 中文长期维护资产

新增：

- `multi-antigravity-orchestrator/AGENTS.md`
- `scripts/AGENTS.md`
- `tests/AGENTS.md`
- `assets/project-AGENTS.md`
- `assets/module-AGENTS.md`

初始化脚本从 UTF-8 Markdown 资产复制中文约束，不在 Windows PowerShell 脚本中内嵌大段中文，避免 PowerShell 5 无 BOM 解析问题。

## 自动测试结果

共 12 项，全部通过：

| 测试组 | 数量 | 覆盖 |
|---|---:|---|
| `run_worker_tests.ps1` | 4 | 阻塞终态、stdout/stderr 隔离、独立 handoff、超时终止进程树 |
| `run_multi_tests.ps1` | 8 | 中文模板初始化、schema-v3 约束链、双 Implementer 并发、Acceptor 后置、产品审计、唯一 run、依赖跳过、越界拒绝 |

额外结果：

- 7 个 PowerShell 文件全部通过 AST 解析。
- Skill Creator `quick_validate.py` 通过。
- 运行时代码禁用机制扫描为 0：无权限绕过、无 `--new-project`、无 Hook、无权限设置写入、无后台脚本。
- `SKILL.md` 51 行，主 Runner 772 行，单 Worker Runner 169 行，全部满足复杂度预算。
- 源码与安装版均为 16 个文件，逐文件 SHA-256 差异为 0。

## 真实 Antigravity 冒烟

独立冒烟项目：`C:\Users\Dokupe\Desktop\moacode_workspace\antigravity-v3-smoke`。

真实运行：

- run ID：`20260724T031808395Z-de5f9d42`
- 真实 `agy` 已启动。
- Supervisor 保持同一阻塞句柄并在 15 秒返回终态。
- 聚合：0 success / 1 failed。
- 产品改动：0。
- 产品审计违规：0。
- 诊断：`external-permission-blocked`、`result-json-missing`、`report-md-missing`。
- 本轮残留 `agy --print` 进程：0。
- 本轮残留单 Worker Wrapper：0。

该结果证明新版 Supervisor 没有失联，剩余阻塞是 Antigravity Headless 写权限。根据新 Harness，此类问题属于外部环境配置，Skill 不再自动修改权限、创建 Project、注入 Hook 或继续重试。

## 目标项目迁移

保留旧 v5 任务目录作为历史证据，新建：

`C:\Users\Dokupe\Desktop\秋招\coding\coding wb\.codex\orchestration\modular-foundation-v3-rebuild-20260724`

新计划已通过 schema-v3 校验：

- 后端与前端最大并发 2，写入范围互不重叠。
- 验收 Worker 依赖二者并只写 `tests/acceptance/`。
- 三个 Worker 契约恢复 Worker 自测，不再使用 Supervisor 代跑命令。
- 权限不足时 Worker 必须返回阻塞，不得扩权。

由于独立真实冒烟已确认外部写权限阻塞，本轮没有继续消耗三个真实产品 Worker，也没有修改目标项目产品文件。

## 当前边界

1. 真实三 Worker 产品验收等待用户在 Antigravity 外部配置中为目标 Project 提供 Headless 所需写权限。
2. Skill 不检查或写入权限配置；权限不足只返回安全诊断。
3. 源码重构当前仍在 Git 工作区，尚未提交或推送。
4. 冒烟目录是本轮临时证据，完成日志记录后可以删除；真实 run 的关键信息已记录在本节。

## 2026-07-24 Windows 长任务与 Host 权限迭代

### 上一版本的问题

1. Windows 默认 `--sandbox` 路径在真实 Antigravity 1.1.6 中反复请求 `escalate_admin()`；Supervisor 虽能正确返回终态，但真实 Worker 无法完成工作。
2. 首次显式 Host run `20260724T043759133Z-059c9f72` 已完成后端代码和 14 项测试，却因 `constraint_updates` 使用 `file`、`description` 错误键名而被协议门禁拒绝；前端和验收因此跳过。
3. 修复 handoff 提示后的 run `20260724T044259517Z-542494f0` 仍在验证命令处 soft-deny。真实会话证据显示：契约与 allow 规则使用 `./venv/Scripts/python.exe`，Worker 实际申请的是 `.\venv\Scripts\python.exe`。Antigravity 终端命令权限按 token 精确匹配，未把两种路径分隔符视为等价。
4. 旧 Host 预检只确认“至少有一条 command allow”，没有防止等效全命令正则 `command(.*)`。

### 本版本约束

- 默认模式继续保留 `--sandbox`；只有用户明确授权时才使用 `-AllowWindowsHostCommands`。
- Host 模式只省略 `--sandbox`，仍禁止 `--dangerously-skip-permissions`、`command(*)`、`command(.*)`、`unsandboxed(...)`、`escalate_admin(...)` 和 `always-proceed`。
- Windows Worker 契约和 settings 中的精确验证命令统一采用 `.\venv\Scripts\python.exe` 形式，不使用正则扩大命令权限。
- Worker handoff 的 `constraint_updates` 每项只能包含 `path`、`summary`、`reason`；只报告当前 run 的净变化。
- Codex 只等待 Supervisor 的原始阻塞句柄，运行中不轮询日志；权限问题只在终态后读取失败证据。

### 本版本实现

- 新增显式 Windows Host 执行参数和 `terminal_execution_mode` 聚合字段。
- Host 启动前读取 CLI 设置并 fail-closed 检查危险权限；测试设置覆盖仅允许配合 Fake Worker。
- Prompt 明确要求逐字保留验证命令的 token 与路径分隔符。
- Fake Worker 支持断言必须包含或禁止 `--sandbox`。
- 增加 Host 默认/显式模式、危险权限、handoff 键名和当前 run 变化一致性回归。
- 源码与安装版 16 个文件逐文件同步，SHA-256 差异为 0。

### 验证结果

- 单 Worker Fake 测试：4/4 通过。
- 多 Worker Fake 测试：11/11 通过。
- 所有 PowerShell 脚本 AST 解析通过。
- Skill Creator `quick_validate.py` 在 `PYTHONUTF8=1` 下通过；未修改 Skill 内容规避 Windows GBK。
- 真实 run `20260724T044921985Z-dae5c673`：3 success / 0 failed / 0 skipped，耗时 233 秒，`terminal_execution_mode=windows-host-explicit`，产品审计 4 个改动文件、0 个违规。
- 后端：14 项测试通过；前端：9 项测试通过；独立验收：32 项合并测试、旧版 smoke 16/16、环境检查和 `pip check` 全部通过。
- Codex 在 run 结束后独立复验同一组根质量门，结果一致。仅存在 Matplotlib/Pyparsing 弃用警告。
- 三个真实 Worker 均未暴露权威 Token 计数，终态按协议记录为 `unavailable`，未按日志或文件大小估算。

### 未解决项

- 本轮是 Phase 1 数据模型、验证、补偿和预览适配基础；物理 GDS 生成、规范化几何对比和签名基线仍属于 Phase 2。
- Host 预检仍不从 Markdown 推断命令；这是刻意保留的简化边界。Windows 契约维护者必须保持合同命令与精确 allow 规则逐字一致。

## v1.1.0：合同命令预检与差异审计

### 上一版本的问题

1. Host 预检只确认存在窄 `command(...)` 规则，没有逐条比对 Worker 合同命令。真实项目因此出现 `tests/backend` 与 `tests\backend` 不一致、部分命令未授权时仍启动 Worker的无效消耗。
2. `checks` 可以是任意字符串数组，Runner 无法确认 Worker 是否执行了全部合同命令、是否报告合同外命令或是否以非零退出码宣称成功。
3. 产品审计只返回数量和违规路径，Codex 容易为确认改动而重读完整文件。
4. 初始化器默认加入 `output/`，与治理文档的 `src/`、`tests/`、`docs/` 不一致。
5. 成功后的 Skill 指令没有明确限制复核范围和根质量门次数。

### 本版本约束

- 保持 schema-v3，不向 `PLAN.json` 增加命令字段。
- Worker Markdown 合同必须有唯一 `## Verification` 小节；小节内恰好一个 `powershell` fenced block，允许块外说明文字以兼容 v1.0.0 合同。
- 合同命令只作为内存派生数据用于 Host 权限预检和 handoff 审计，Supervisor 永不执行它们。
- Host 模式逐条要求精确 `command(<contract text>)` allow 规则，缺失时在创建 run 目录前返回 `contract-command-permission-missing`。
- `checks` 每项严格使用 `command`、`exit_code`、`result`、`declared`；成功 Worker 必须完整覆盖合同命令且全部通过。
- 每个 run 写独立 `change-manifest.json`；Codex 成功后只读 handoff、变更清单和 diff，并统一执行一次根质量门。
- 不增加 Hook、权限编辑、客户端私有会话读取、命令代理或后台轮询。

### 本版本实现

- `validate_multi_plan.ps1` 解析 Verification block，拒绝重复标题/代码块、空块、重复命令、续行、分号串联和动态环境变量，并添加 `resolved_verification_commands`。
- `run_multi_antigravity.ps1` 在创建 run 目录前逐字比对全部合同命令和 Host allow 规则。
- Runner 验证结构化 `checks`，拒绝缺字段、未声明、重复、非零成功和覆盖不全。
- 产品快照改为生成 added/modified/deleted 记录，保存前后 SHA-256、Worker 归属、报告状态和违规原因；聚合终态只引用清单路径。
- `initialize_multi_project.ps1` 默认 `allowed_roots` 改为 `src/`、`tests/`、`docs/`。
- `SKILL.md` 明确一次差异复核和一次根质量门；`agents/openai.yaml` 同步命令预检与差异审计描述。

### 自动验证

- 单 Worker 测试：4/4 通过。
- 多 Worker 测试：18/18 通过，新增覆盖：合同命令未授权、路径分隔符差异、部分授权、危险权限、Verification 语法、结构化 checks、诊断脱敏、三类文件状态与初始化器治理一致性。
- 所有 PowerShell 文件 AST 解析通过。
- Skill Creator `quick_validate.py` 通过。
- 主 Runner 891 行、单 Worker Runner 169 行、`SKILL.md` 75 行，满足复杂度预算。
- 源码与安装版16个文件逐文件 SHA-256 一致。

### 真实前向测试

- 首次只读预检发现 v1.0.0 合同在 Verification 标题与代码块之间存在说明文字；Runner 在创建 run 前停止，未启动 Worker。协议随后调整为允许块外说明文字，同时保持小节内唯一代码块。
- 成功 run：`20260724T061908563Z-2971c1aa`。
- 真实 Antigravity：3 success / 0 failed / 0 skipped，耗时294秒，Windows Host模式。
- 6条合同命令全部生成并通过结构化 checks 审计；无合同外命令。
- `change-manifest.json` 正确记录0个产品改动，产品审计0违规。
- Codex 未复读源码，只统一执行一次根质量门：50 pytest通过、旧版 smoke 16/16、环境检查和 `pip check` 通过。
- 三个 Worker Token 仍为客户端未提供的 `unavailable`，未估算。

### 留给 v1.2.0

- `-RetryFromRun`、失败节点选择和成功上游哈希复用尚未实现。
- 当前客户端没有进程级命令白名单接口；v1.1.0 验证合同、精确权限和结构化 handoff，但不宣称能阻止 Agent 在运行时尝试一个未授权命令。
