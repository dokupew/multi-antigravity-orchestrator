---
name: multi-antigravity-orchestrator
description: Coordinate maintained multi-worker Antigravity CLI implementations on Windows. Codex establishes a durable PROJECT.json registry plus project/module AGENTS.md constraint chains, assigns modules and orderly write roots, starts one supervised process in blocking or background mode, and decides from isolated aggregate results and deterministic quality gates. Use for complex multi-component builds, long-running work, iterative maintenance of previously owned modules, parallel implementation, isolated context windows, or dependent acceptance checks. The skill protects planner context but may increase total worker and aggregate token usage.
---

# Multi-Antigravity Orchestrator

Supervise fresh Antigravity CLI workers while Codex retains project governance, planning, deterministic final validation, and the final decision.

Read [references/project-governance.md](references/project-governance.md) for project initialization or maintenance. Read [references/protocol.md](references/protocol.md) when writing or diagnosing a plan. Read [references/background-execution.md](references/background-execution.md) before starting work likely to outlast one normal Codex tool call.

## 1. Establish durable project governance

1. Inspect the relevant existing layout and `AGENTS.md` hierarchy.
2. Run `scripts/initialize_multi_project.ps1` for a new project or to register new modules. It preserves existing constraints and maintains `.codex/orchestration/PROJECT.json`.
3. Keep project-wide rules and executable final quality gates in root `AGENTS.md`. Keep module ownership, interfaces, conventions, tests, and durable invariants in module `AGENTS.md` files.
4. Keep allowed roots, module IDs, module write roots, and module constraint chains in `PROJECT.json`. Do not duplicate them in every task plan.
5. Let a module owner update its own constraints only inside its registered write roots and report each update. Keep `PROJECT.json` and root governance Codex-owned during ordinary implementation.

## 2. Write a version-3 plan and contracts

Create `.codex/orchestration/<task>/PLAN.json` and immutable contracts under `.codex/orchestration/<task>/workers/`.

```json
{
  "schema_version": 3,
  "task_slug": "example-task",
  "max_concurrency": 3,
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
    },
    {
      "id": "acceptor",
      "cli": "antigravity",
      "role": "acceptor",
      "task_path": ".codex/orchestration/example-task/workers/acceptor.md",
      "model": "gemini-3.6-flash-high",
      "depends_on": ["backend"],
      "write_scope": [],
      "module_ids": ["backend"],
      "timeout_minutes": 15
    }
  ]
}
```

State each worker's objective, module responsibility, interface boundaries, acceptance checks, and stop conditions. The validator derives the ordered constraint chain from `PROJECT.json` and rejects module ownership mismatches or omitted ancestor `AGENTS.md` files.

Require one acceptor to cover every implementer. Parallel workers need disjoint scopes and modules.

## 3. Select one execution mode

Use blocking mode for short work:

```powershell
$skillRoot = Join-Path $env:USERPROFILE ".codex/skills/multi-antigravity-orchestrator"
$runner = Join-Path $skillRoot "scripts/run_multi_antigravity.ps1"
& $runner -ProjectRoot $projectRoot -TaskSlug $taskSlug -AutoApproveWorkerTools
```

Use `-AutoApproveWorkerTools` only after explicit authorization. It never bypasses authentication or permission controls. Each invocation creates a unique `.codex/orchestration/<task>/runs/<run-id>/`; wait on the same blocking handle and do not inspect live logs.

Use background mode for long work:

```powershell
$starter = Join-Path $skillRoot "scripts/start_multi_antigravity_background.ps1"
$checker = Join-Path $skillRoot "scripts/check_multi_antigravity_background.ps1"
$run = & $starter -ProjectRoot $projectRoot -TaskSlug $taskSlug -AutoApproveWorkerTools | ConvertFrom-Json
# On a later user request or supported sparse wakeup, check exactly once:
$status = & $checker -ProjectRoot $projectRoot -TaskSlug $taskSlug | ConvertFrom-Json
```

Return promptly after background start. Do not simulate waiting with repeated Codex tool calls. If a supported task-scoped automation is available, use a sparse 5-10 minute wakeup that performs one check per activation and stop it after `terminal` or `failed`. Otherwise preserve the run ID and check only when the user asks or the product wakes the task.

## 4. Decide and validate

- Background `running`: report that supervision continues and retain the run ID; do not inspect logs.
- Background `failed`: report the compact reason and named log paths. Inspect them only to diagnose the failure.
- Background `terminal`: branch on the embedded aggregate `signal.result_status`.
- Aggregate `success`: review changed files, constraint updates, and known/unknown worker token usage. Then run the deterministic gates recorded in applicable `AGENTS.md` files.
- `partial` or `blocked`: inspect only the terminal summary and named blocker artifacts. Make a targeted new run; never reinterpret a timed-out handoff as success.

Treat `token_usage.source: client` as authoritative. Keep unknown counts as `unavailable`; never infer them from authentication logs or file sizes.

Use schema v1/v2 only for existing plans. Create new work as schema v3.
