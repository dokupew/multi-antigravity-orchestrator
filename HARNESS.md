# Multi-Antigravity Orchestrator Harness

## 1. Objective

Create a reusable Codex Skill that keeps Codex in the planner/final-decision role while one supervised PowerShell process launches multiple fresh Antigravity CLI workers. Each worker receives a bounded contract and an independent model context. Antigravity workers implement and validate; Codex receives one compact terminal summary instead of process logs.

The first release supports multiple instances of the actual local `agy` CLI on Windows. The internal worker schema must leave room for future CLI adapters, but unknown CLI types must fail closed rather than execute arbitrary commands.

## 2. Deliverable layout

```text
multi-antigravity-orchestrator-repo/
  HARNESS.md                         # governing design; never packaged as Skill context
  multi-antigravity-orchestrator/
    SKILL.md
    agents/openai.yaml
    scripts/initialize_multi_project.ps1
    scripts/run_multi_antigravity.ps1
    scripts/start_multi_antigravity_background.ps1
    scripts/check_multi_antigravity_background.ps1
    scripts/validate_multi_plan.ps1
    references/background-execution.md
    references/protocol.md
    tests/run_fake_worker_tests.ps1
    tests/run_v2_governance_tests.ps1
    tests/run_v3_manifest_tests.ps1
    tests/run_background_wait_tests.ps1
    tests/fake_agy.ps1
```

Do not add a README, changelog, installation guide, or duplicate user documentation inside the Skill.

## 3. Operating model

1. For a maintained project, Codex ensures a root `AGENTS.md`, one `AGENTS.md` in every owned module, and `.codex/orchestration/PROJECT.json`. Root constraints govern the project; deeper constraints refine but may not weaken parent constraints.
2. `PROJECT.json` is the durable registry of allowed roots, project constraints, module IDs, module write roots, and module constraint chains. Task plans reference it instead of duplicating project structure.
3. Codex writes `.codex/orchestration/<task>/PLAN.json` plus one immutable `.codex/orchestration/<task>/workers/<worker-id>.md` contract per worker. Version-1/2 plans remain readable for compatibility but are not the default for new work.
4. Codex assigns module IDs, role, dependencies, model, timeout, and non-overlapping write scopes to each worker. The validator derives and verifies the ordered constraint chain from `PROJECT.json`.
5. For a short task, Codex makes one blocking invocation of `run_multi_antigravity.ps1`. For a long task, Codex starts the same supervisor once through `start_multi_antigravity_background.ps1`, records the returned run ID, and leaves supervision in the background process.
6. The supervisor preflights `agy` and requested models, validates and hashes the project registry, plan, and contracts, then schedules ready workers up to a bounded concurrency limit.
7. Each worker starts a fresh `agy` process, reads its derived constraint chain before editing, and writes handoff files into a unique `.codex/orchestration/<task>/runs/<run-id>/workers/<worker-id>/` directory.
8. The supervisor validates every handoff, verifies the registry/plan/contracts stayed immutable, audits constraint updates and structured token usage, enforces dependency and write-scope rules, and returns one aggregate terminal JSON object containing compact reports.
9. On aggregate success, Codex reviews the terminal object and runs the deterministic repository quality gates recorded in the applicable `AGENTS.md` files. Acceptor prose is evidence, not a substitute for executable checks. Codex may inspect artifacts for a reported blocker, protocol failure, unresolved risk, failed gate, or explicit user request.
10. Background status checks are one-shot reads. They never contain an internal polling loop and never dump raw worker logs. When a task is still running, Codex waits for a user request or a supported sparse wakeup/heartbeat rather than repeatedly re-entering the model.

## 4. Plan contract

New `PLAN.json` files use schema version 3, are UTF-8 JSON, at most 24 KiB, and contain exactly these top-level fields:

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

Requirements:

- Worker IDs and task slugs use lowercase letters, digits, and hyphens only.
- Allow 1-8 workers and concurrency 1-3.
- Accept only `cli: antigravity` in all versions.
- Worker contracts are project-relative, remain inside `.codex/orchestration/<task>/workers/`, and are at most 12 KiB each. Legacy version-1 contracts may remain in `specs/<task>/workers/`.
- `project_manifest` must resolve to `.codex/orchestration/PROJECT.json`. The manifest is immutable during a run and at most 24 KiB.
- The manifest's `allowed_roots` declares the only durable product/document roots workers may modify. It must not include `.codex/`, `specs/`, `.orchestrator/`, or the project root.
- The manifest's `project_constraints` lists existing root governance Markdown files, normally `AGENTS.md`.
- The manifest defines unique modules with `id`, `write_roots`, and ordered `constraints`. Module write roots are disjoint. Module constraints must exist and be inside that module's roots.
- Every worker declares `module_ids`. The validator derives its constraint chain as project constraints followed by the selected modules' constraints and rejects omitted ancestor `AGENTS.md` files.
- Project constraints remain Codex-owned during normal implementation. A worker may update a module constraint only when that file is within its write scope and the update is reported explicitly.
- Dependencies form an acyclic graph and reference existing workers.
- Parallel write scopes must be disjoint. Empty `write_scope` means read-only.
- At least one `acceptor` must depend directly or transitively on every implementer. An acceptor may be read-only; it must run after implementation workers and record independent acceptance checks.
- Reject absolute paths, parent traversal, project-root write scope, duplicate workers, duplicate scopes, dependency cycles, self-dependencies, and unknown fields that would weaken deterministic validation.

## 5. Worker handoff

Each worker writes these isolated files inside its current run directory:

- `workers/<id>/result.json`, at most 12 KiB, with exactly `status`, `changed_files`, `checks`, `risks`, `constraint_candidates`, `constraint_updates`, and `token_usage` for schema version 3.
- `workers/<id>/report.md`, at most 4 KiB, with headings `Outcome`, `Deliverables`, `Checks`, `Risks`, `Constraint Candidates`, `Constraint Updates`, and `Token Usage`.

Normalize unambiguous status aliases to `success`, `partial`, or `blocked`. Every reported changed file must be a safe project-relative path within that worker's declared write scope. Use `unavailable` for unknown token use.

`token_usage` contains `input_tokens`, `cached_input_tokens`, `output_tokens`, `reasoning_output_tokens`, `total_tokens`, and `source`. Use non-negative integers and `source: client` only when the client exposes authoritative counts; otherwise use null counts and `source: unavailable`. Never infer usage from authentication logs or file sizes. Aggregate only known worker counts and report how many workers remain unknown.

Each constraint update records `path`, `summary`, and `reason`; the path must be present in the manifest-derived constraint chain, reside in the worker's write scope, and also appear in `changed_files`. The aggregate terminal object must report schema version, event, transport/result status, task slug, run ID/directory and plan hash, elapsed time, maximum and actual concurrency, counts by worker status, known/unknown token usage, and a compact ordered list of per-worker IDs, roles, models, durations, statuses, reports, validated changed files, and validated constraint updates. Do not embed raw CLI logs, prompts, credentials, account identifiers, or authentication material.

## 6. Scheduling and failure rules

- Start only workers whose dependencies completed with `success`.
- Run ready workers concurrently only when their write scopes are pairwise disjoint; otherwise serialize them.
- If a worker returns `partial`, `blocked`, times out, exits non-zero, or violates the protocol, do not start its dependents. Mark them `skipped-dependency`.
- Do not reconnect, continue a conversation, or poll a worker from Codex. The supervisor alone monitors processes and writes heartbeats.
- Stop a timed-out process tree. Never retry for liveness. Targeted retry is a new supervisor invocation after Codex updates only the failed worker contract or plan and the previous run has reached a terminal state.
- A caller-supplied run ID must match the canonical run-ID format and must fail if its run directory already exists. This prevents stale handoff reuse and lets a background launcher publish the expected signal path before starting the supervisor.
- At most one active background run may exist for a task slug. The launcher must reject a second start while the recorded process is alive and no terminal signal exists. A terminal or provably dead record may be superseded by a new run.
- Start background supervisors with a hidden window and redirect their standard output and error to task-scoped files under `.codex/orchestration/<task>/background/`. The active-run record must contain only operational metadata, never secrets or prompts.
- A background status check returns exactly one compact snapshot: `running`, `terminal`, or `failed`. `failed` means the recorded process exited without its expected terminal signal; it reports log paths but does not read or embed those logs.
- The worker may not edit `PLAN.json`, any worker contract, the Skill source, or another worker's handoff directory during a project task.
- `-AutoApproveWorkerTools` is allowed only after explicit user authorization, but it may never add `--dangerously-skip-permissions` or another permission bypass. The maximum unattended mode is the client's ordinary sandboxed `accept-edits` behavior; other permission prompts remain stop conditions.

## 7. Security boundaries

- Resolve and invoke the actual `agy` application. Do not substitute an internal agent, use GUI automation, probe local endpoints, or accept arbitrary executable/argument values from `PLAN.json`.
- Sandbox every worker to the named project root.
- Never bypass authentication, licensing, workspace policy, or sandbox restrictions.
- Validate all joined paths by resolved absolute prefix comparison.
- Keep secrets out of prompts, plans, reports, logs returned to Codex, and terminal JSON.

## 8. Skill behavior

Keep `SKILL.md` concise. It must tell Codex how to initialize or inspect project governance, plan an orderly layout, write the plan/contracts, select blocking or background execution, and branch on aggregate `result_status`. Put detailed schemas and invariants in `references/protocol.md`, background waiting behavior in `references/background-execution.md`, and project-maintenance rules in `references/project-governance.md`.

The Skill must not claim that multiple workers reduce total token consumption. State instead that it protects the planner's context and can reduce expensive planner-model usage while worker and aggregate token usage may rise.

## 9. Acceptance tests

1. Run the Skill Creator initializer rather than hand-scaffolding the Skill.
2. Validate `SKILL.md` and `agents/openai.yaml` with the Skill Creator tools.
3. Parse every PowerShell file with the PowerShell parser and fail on syntax errors.
4. Use a fake `agy` adapter in a temporary project to prove two independent workers overlap in time, a dependent acceptor starts only after both succeed, isolated result/report paths are used, and the aggregate result is `success`.
5. Prove rejection of dependency cycles, overlapping parallel write scopes, absolute/traversal paths, unknown CLI types, missing/oversized reports, changed files outside ownership, and mutation of the plan or worker contract during execution.
6. Prove timeout kills the worker tree and causes dependents to be skipped.
7. Do not launch paid/live Antigravity child tasks during automated acceptance tests; a live `agy models` preflight may be reported separately if available.
8. Leave no active fake worker processes after tests.
9. Prove schema-version-2 enforcement for allowed roots, ordered constraint chains, reported module-constraint updates, and rejection of undeclared constraint edits.
10. Prove every invocation uses a unique run directory and cannot consume stale handoffs from an earlier run.
11. Prove the runner never emits or executes `--dangerously-skip-permissions`.
12. Require maintained projects to record deterministic final quality gates in `AGENTS.md`; do not declare completion from acceptor prose alone.
13. Prove schema-version-3 project manifest validation, module ownership enforcement, automatic constraint-chain derivation, ancestor `AGENTS.md` discovery, and manifest immutability.
14. Prove structured token usage validation and aggregate known/unknown counts without reading authentication logs.
15. Prove background launch returns promptly while the fake worker continues, one-shot checks report running then terminal, duplicate active launch is rejected, and no fake worker process remains.
16. Prove a caller-supplied run ID cannot reuse an existing run directory and background failure without a terminal signal returns only compact metadata and log paths.
17. Do not implement long-task waiting as a frequent Codex polling loop. When supported, use a sparse current-task wakeup that checks once per activation and removes or stops itself after terminal state; otherwise leave the run detached and check only on user request.

## 10. Installation

Develop and validate under this repository first. After all checks pass, copy the validated `multi-antigravity-orchestrator/` directory to the active Codex Skill directory as a separate installation step. Do not overwrite `low-token-orchestrator`.
