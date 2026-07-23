# Background Execution

Use this mode when worker timeouts, visual QA, builds, or dependent acceptance are likely to outlast a normal Codex tool call.

## Start once

Run `scripts/start_multi_antigravity_background.ps1` with the same project, task, timeout, CLI, and approval arguments accepted by the blocking runner. The starter returns compact JSON containing the run ID, PID, expected signal path, and task-scoped stdout/stderr paths. Preserve the run ID in the task context.

The launcher creates no product files. Runtime artifacts stay under `.codex/orchestration/<task>/`; worker deliverables remain restricted by their registered module write roots.

## Wake sparsely

Preferred order:

1. If the Codex product exposes task-scoped automation or wakeups, schedule one at a 5-10 minute interval. Each activation runs the checker once. Stop or delete the wakeup immediately after `terminal` or `failed`.
2. Otherwise, end the current turn after reporting the background run ID. Run the checker once when the user asks for status or another supported event wakes the task.

Never keep the planner active with a manual polling loop, repeated terminal reads, or frequent one-minute wakeups. Supervisor heartbeats are local liveness evidence for diagnostics; they are not a reason to wake Codex.

## Interpret one snapshot

- `running`: supervision is healthy according to process identity; report elapsed time only when useful.
- `terminal`: use `signal.result_status` and continue with the Skill's deterministic final quality gates.
- `failed`: the supervisor exited without a valid signal or the active record is invalid. Report the reason and log paths. Read only the specific diagnostic log needed before a targeted restart.

Starting again is a new isolated run. Never reuse an old run ID, run directory, or handoff.
