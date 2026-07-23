# Project Governance and Layout

Use this reference for maintained repositories and repeat iterations. Skip initialization only when equivalent project and module governance already exists.

## Canonical layout

```text
project-root/
  AGENTS.md
  src/
    <module>/
      AGENTS.md
  tests/
  docs/
  output/
  .codex/
    orchestration/
      PROJECT.json
      <task-slug>/
        PLAN.json
        workers/
          <worker-id>.md
        runs/
          <run-id>/
            workers/<worker-id>/{result.json,report.md,antigravity-cli.log}
            antigravity-preflight.log
            supervisor-heartbeat.json
            multi-signal.json
        latest-signal.json
```

Adapt durable roots to an existing repository instead of moving established files. Register them once in `.codex/orchestration/PROJECT.json`. Never use `.codex/`, `specs/`, `.orchestrator/`, or the project root as a product write scope.

## Project registry

`PROJECT.json` is Codex-owned and immutable during worker runs. It prevents task plans from drifting apart over time.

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

- Give each maintained module a stable slug ID.
- Keep module write roots disjoint. Register source and matching test roots under the same module when they evolve together.
- List module constraints from broadest to most specific. The validator also discovers ancestor `AGENTS.md` files below a write scope and rejects an incomplete registry.
- Add or reorganize modules in a separate Codex-governed maintenance step, never inside a parallel implementation worker.

## Constraint hierarchy

1. `AGENTS.md` at the project root defines architecture, directory ownership, shared interfaces, quality gates, and rules that no module may weaken.
2. `<module>/AGENTS.md` defines that module's responsibility, public interfaces, local conventions, tests, and maintenance invariants.
3. The validator derives a worker's constraints from project constraints plus the selected `module_ids`; the worker reads them in order before editing. Later files refine earlier files but may not contradict them.
4. Root constraints are Codex-owned during ordinary implementation. Change them in a separately reviewed governance step.
5. A module owner may update its module `AGENTS.md` when a durable invariant changes. Update the constraint before or together with the code, include it in `changed_files`, and record `path`, `summary`, and `reason` in `constraint_updates`.
6. Do not put one-off task instructions in `AGENTS.md`; keep those in the immutable worker contract.

## Required planning pass

Before writing a plan:

1. Inventory only the relevant existing roots and applicable `AGENTS.md` files.
2. Reuse the repository's established layout. For a new project, initialize `src/<module>/`, `tests/`, `docs/`, and `output/` rather than inventing product folders at the root.
3. Register each durable directory in one `PROJECT.json` module, then assign module IDs to workers. Parallel workers must not share a module or product scope.
4. Put orchestration plans, contracts, logs, handoffs, and signals only under `.codex/orchestration/`.
5. Keep generated deliverables under the declared `output/` root and temporary rendering/cache files under an existing ignored temporary root.
6. Record deterministic final commands and expected outcomes in `AGENTS.md`. Codex runs these after aggregate success because worker reports can be mistaken or incomplete.

## Minimal project `AGENTS.md`

```markdown
# Project Constraints

## Architecture and layout
- Application source belongs under `src/`; tests under `tests/`; maintained documentation under `docs/`; generated deliverables under `output/`.
- Orchestration artifacts belong under `.codex/orchestration/`.

## Shared interfaces
- Record stable cross-module contracts here.

## Quality gates
- Record executable repository-wide build, test, security, and acceptance commands with expected outcomes here.

## Maintenance
- Module `AGENTS.md` files may refine these rules but may not weaken them.
```

## Minimal module `AGENTS.md`

```markdown
# Module Constraints

## Responsibility
- State what this module owns and explicitly does not own.

## Public interface
- Record APIs, file formats, events, or imports relied on by other modules.

## Local conventions
- Record non-obvious implementation and dependency rules.

## Verification
- Record the smallest deterministic checks required after a change.

## Maintenance
- Update this file when a durable invariant changes; do not add one-off task notes.
```
