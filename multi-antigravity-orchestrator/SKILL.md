---
name: multi-antigravity-orchestrator
description: 在 Windows 上由 Codex 统筹多个真实 Antigravity CLI Worker，按模块约束和依赖关系完成复杂多组件实现、长期迭代与独立验收。适用于前后端分工、模块化维护、长任务阻塞等待和需要独立 Acceptor 的工程；不用于简单问答或单文件小改动。
---

# Multi-Antigravity Orchestrator

Codex 负责任务拆分、项目约束和最终判断；真实 Antigravity Worker 负责实现、自测和 handoff。

项目初始化或维护时读取 [项目治理](references/project-governance.md)。编写计划、诊断终态或定向重试时读取 [运行协议](references/protocol.md)。修改本 Skill 时先读取同目录及下级 `AGENTS.md`。

## 1. 建立项目治理

1. 检查项目根 `AGENTS.md`、模块 `AGENTS.md` 和 `.codex/orchestration/PROJECT.json`。
2. 新项目或新增模块时运行 `scripts/initialize_multi_project.ps1`；不得覆盖已有约束。
3. 根约束保存跨模块规则和最终质量门；模块约束保存所有权、接口、约定、测试入口和长期不变量。
4. 工程文件按模块写入根归位，运行产物只进入 `.codex/orchestration/<task>/runs/<run-id>/`。

## 2. 编写唯一的 schema-v3 计划

在 `.codex/orchestration/<task>/` 下创建 `PLAN.json` 和 `workers/<id>.md`：

```json
{
  "schema_version": 3,
  "task_slug": "example-task",
  "max_concurrency": 2,
  "project_manifest": ".codex/orchestration/PROJECT.json",
  "workers": [
    {
      "id": "backend",
      "cli": "antigravity",
      "role": "implementer",
      "task_path": ".codex/orchestration/example-task/workers/backend.md",
      "model": "gemini-3.6-flash-high",
      "depends_on": [],
      "write_scope": ["src/backend/", "tests/backend/"],
      "module_ids": ["backend"],
      "timeout_minutes": 45
    }
  ]
}
```

- Implementer 必须有独立写入范围；Acceptor 必须依赖其覆盖的 Implementer，可写独立验收模块，但不得修改实现模块。
- 无依赖且写入范围不重叠的 Worker 才能并发，最大并发数为 3。
- Worker 契约写清目标、禁止修改项、模块边界、handoff 和停止条件，并包含唯一 `## Verification` 与单行 PowerShell 命令代码块；格式详见[运行协议](references/protocol.md)。
- Worker 先读取派生约束链；修改自己的模块约束时必须在 handoff 中报告。

## 3. 保持一个阻塞句柄

```powershell
$runner = Join-Path $env:USERPROFILE ".codex/skills/multi-antigravity-orchestrator/scripts/run_multi_antigravity.ps1"
& $runner -ProjectRoot $projectRoot -TaskSlug $taskSlug
```

如果用户已经配置了 Antigravity Project，可显式传入 `-AntigravityProjectId`。Skill 不发现、创建或修改 Project，也不修改全局/Project 权限。

Windows 默认沙箱反复返回 `escalate_admin()` 且用户明确授权改变执行策略时，先按[运行协议](references/protocol.md)检查实际 CLI 权限，再显式传入 `-AllowWindowsHostCommands`。该模式只省略 `--sandbox`，拒绝通配、沙箱外、管理员升级和 `always-proceed` 权限；不要把它设为默认值。

Host 模式会在创建 run 目录前逐条检查合同命令是否有精确 allow 规则。预检失败时只修订合同或请用户配置缺失的精确规则；不要启动 Worker，也不要自动编辑权限。

长任务与短任务使用同一个 Runner。工具返回原生继续句柄时，只等待该句柄；不得启动后台副本、轮询状态文件、重连会话或检查活跃 Worker 的日志。

## 4. 权限边界

- 只调用真实 `agy`；默认使用 `--sandbox --mode accept-edits --add-dir`，显式 Windows Host 模式仅省略 `--sandbox`。
- 禁止 `--dangerously-skip-permissions`、Hook 注入和权限配置写入。
- Headless 权限不足是外部环境阻塞。终态后报告简短诊断并停止，不自动重试或扩权。

## 5. 根据聚合结果决策

- `success`：先读聚合终态、Worker handoff 和 `change-manifest.json`，只检查变更文件的 diff，然后统一运行一次根 `AGENTS.md` 最终质量门。只有报告、diff、审计或测试互相矛盾时才展开完整文件。
- `partial` 或 `blocked`：只读取聚合报告和被点名的失败证据；修订相关 Worker 契约后创建新 run。
- 不从原始认证、权限或 CLI 日志推断 Token；未知值保持 `unavailable`。
