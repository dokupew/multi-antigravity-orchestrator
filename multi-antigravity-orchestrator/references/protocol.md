# Multi-Antigravity Orchestrator Protocol

## Contents

1. Durable project registry
2. Version-3 task plan
3. Derived constraint chains
4. Worker handoff and token usage
5. Run isolation
6. Background execution
7. Scheduling and failure rules
8. Aggregate result
9. Version compatibility

## 1. Durable project registry

Store `.codex/orchestration/PROJECT.json` as UTF-8 JSON no larger than 24 KiB. It contains exactly `schema_version`, `allowed_roots`, `project_constraints`, and `modules`.

```json
{
  "schema_version": 1,
  "allowed_roots": ["src/", "tests/", "docs/", "output/"],
  "project_constraints": ["AGENTS.md"],
  "modules": [
    {
      "id": "backend",
      "write_roots": ["src/backend/", "tests/backend/"],
      "constraints": ["src/backend/AGENTS.md"]
    }
  ]
}
```

Registry invariants:

- `schema_version` is exact integer `1`.
- `allowed_roots` is a non-empty array of safe project-relative roots. Reject the project root, `.codex/`, `specs/`, and `.orchestrator/`.
- `project_constraints` is a non-empty array of existing project-relative Markdown files.
- `modules` is a non-empty array. Each module contains exactly `id`, `write_roots`, and `constraints`.
- Module IDs match `^[a-z0-9][a-z0-9-]{0,62}$` and are unique.
- Module write roots are inside `allowed_roots` and do not overlap another module's roots.
- Module constraints exist, are ordered broadest-to-most-specific, and reside inside that module's roots.

Codex owns the registry. The supervisor hashes it and rejects any worker-run mutation.

## 2. Version-3 task plan

Create `.codex/orchestration/<task>/PLAN.json` and contracts at `.codex/orchestration/<task>/workers/<worker-id>.md`. The plan is UTF-8 JSON no larger than 24 KiB and contains exactly `schema_version`, `task_slug`, `max_concurrency`, `project_manifest`, and `workers`.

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
    }
  ]
}
```

Worker invariants:

- Allow 1-8 workers, concurrency 1-3, and timeout 1-720 minutes.
- Accept exact `cli: antigravity`; roles are `implementer`, `reviewer`, or `acceptor`.
- `task_path` is the worker's immutable canonical contract and is at most 12 KiB.
- `depends_on` references existing workers and forms an acyclic graph.
- `module_ids` is a non-empty list of registered, unique module IDs.
- Every `write_scope` is safe, inside an allowed root, and owned by one selected module. Empty scope means read-only.
- Parallel workers have disjoint write scopes. At least one acceptor depends directly or transitively on every implementer.

## 3. Derived constraint chains

For schema version 3, workers do not repeat `constraint_paths`. The validator derives the ordered chain:

1. Every `project_constraints` entry in registry order.
2. Each selected module's `constraints` in `module_ids` order.

For every write scope, the validator scans existing ancestor directories for `AGENTS.md`. If one is not in the derived chain, validation fails and Codex must register it before execution.

A constraint file is read-only unless it is inside the worker's write scope. When a module owner changes a writable constraint:

1. Change it before or together with the implementation it governs.
2. Include it in `changed_files`.
3. Add one `constraint_updates` object with exactly `path`, `summary`, and `reason`.
4. Describe it under the report's `Constraint Updates` heading.

The supervisor snapshots constraints at worker start and rejects undeclared changes, false update claims, and updates outside ownership. Use `constraint_candidates` only for proposed rules that were not applied.

## 4. Worker handoff and token usage

Each version-3 worker writes run-specific:

- `result.json`, no larger than 12 KiB, containing exactly `status`, `changed_files`, `checks`, `risks`, `constraint_candidates`, `constraint_updates`, and `token_usage`.
- `report.md`, 1-4096 bytes, with headings `Outcome`, `Deliverables`, `Checks`, `Risks`, `Constraint Candidates`, `Constraint Updates`, and `Token Usage`.

Normalize unambiguous status aliases to `success`, `partial`, or `blocked`. Every changed file must be in `write_scope`. Read-only workers report empty changed files and constraint updates. Handoff paths never belong in product scopes.

`token_usage` contains exactly:

```json
{
  "input_tokens": 1000,
  "cached_input_tokens": 800,
  "output_tokens": 200,
  "reasoning_output_tokens": 50,
  "total_tokens": 1200,
  "source": "client"
}
```

Use non-negative integers and `source: client` only for authoritative client counts. Require cached input no greater than input, reasoning output no greater than output, and total equal to input plus output. When unavailable, set all five counts to `null` and `source` to `unavailable`. Never estimate from authentication logs, elapsed time, report length, or file size.

## 5. Run isolation

Every invocation creates:

```text
.codex/orchestration/<task>/runs/<run-id>/
  workers/<worker-id>/result.json
  workers/<worker-id>/report.md
  workers/<worker-id>/antigravity-cli.log
  antigravity-preflight.log
  supervisor-heartbeat.json
  multi-signal.json
```

The task directory also receives `latest-signal.json`. Unique runs prevent stale handoff acceptance. The terminal aggregate reports `run_id` and `run_dir`.

The runner accepts an optional canonical `RunId` matching `yyyyMMddTHHmmssfffZ-xxxxxxxx`. It rejects an existing run directory instead of consuming stale files.

## 6. Background execution

Long tasks add only task-scoped operational files:

```text
.codex/orchestration/<task>/
  active-run.json
  background/<run-id>.stdout.log
  background/<run-id>.stderr.log
```

The starter owns run-ID generation, starts the ordinary supervisor in a hidden process, redirects its streams, writes `active-run.json`, and returns immediately. It rejects a duplicate when the recorded process identity is still alive and the expected signal is absent. Process identity includes both PID and approximate start time to avoid PID-reuse false positives.

The checker reads one snapshot and exits. `running` includes identity and elapsed time; `terminal` embeds the validated aggregate signal; `failed` includes a compact reason and log paths but no log content. It derives the signal path from the validated task slug and run ID instead of trusting arbitrary paths in the active record.

Do not call the checker in a Codex polling loop. A supported automation may wake the current task every 5-10 minutes, perform one check, and disable itself on `terminal` or `failed`. Without such a wakeup, check only after user input or another product event.

## 7. Scheduling and failure rules

1. Start dependents only after every dependency reports `success`.
2. Skip dependents when a dependency is partial, blocked, timed out, fails validation, or exits unsuccessfully.
3. Stop a timed-out process tree and report `timed-out`; never reinterpret its handoff as success.
4. Never reconnect, continue a worker conversation, or inspect live logs from Codex.
5. Retry only as a new isolated run after the previous run reaches a terminal state.
6. Sandbox every worker to the project root and use the actual `agy` executable.
7. Never pass `--dangerously-skip-permissions`. Auto-approval only selects ordinary sandboxed `accept-edits` behavior after explicit authorization.

## 8. Aggregate result

The compact terminal JSON and run-local signal include task/run identity, plan and project-manifest hashes, elapsed time, concurrency, worker-state counts, worker reports, changed files, constraint updates, per-worker token usage, and aggregate token usage.

Aggregate token usage sums only `source: client` workers and reports `known_workers` and `unknown_workers`. Never present a partial known total as the full Antigravity cost.

Aggregate `success` is necessary but not sufficient. Codex runs deterministic final quality gates from applicable `AGENTS.md` files. Acceptor prose supports but does not replace executable validation.

Do not return raw CLI logs, prompts, credentials, authentication material, or account identifiers.

## 9. Version compatibility

- Version 1: legacy plans/contracts under `specs/<task>/`; no project layout or constraint-update schema.
- Version 2: canonical task paths with inline `project_layout` and explicit worker `constraint_paths`.
- Version 3: canonical task paths, durable `PROJECT.json`, module IDs, derived constraints, and structured token usage.

Retain v1/v2 validation for existing plans. Create new work as version 3.
