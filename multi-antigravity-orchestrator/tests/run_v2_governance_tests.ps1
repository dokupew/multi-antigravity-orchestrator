[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$skillDir = Split-Path $PSScriptRoot -Parent
$runner = Join-Path $skillDir "scripts/run_multi_antigravity.ps1"
$validator = Join-Path $skillDir "scripts/validate_multi_plan.ps1"
$initializer = Join-Path $skillDir "scripts/initialize_multi_project.ps1"
$fakeAgy = Join-Path $PSScriptRoot "fake_agy.ps1"
$tempBase = Join-Path $PSScriptRoot "temp-v2"
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$passed = 0
$failed = 0

function Report-Test {
    param([string]$Name, [bool]$Success, [string]$Details = "")
    if ($Success) {
        $script:passed++
        Write-Host "[PASS] $Name" -ForegroundColor Green
    } else {
        $script:failed++
        Write-Host "[FAIL] $Name" -ForegroundColor Red
    }
    if ($Details) { Write-Host "       $Details" -ForegroundColor Gray }
}

function Write-Text {
    param([string]$Path, [string]$Content)
    $parent = [System.IO.Path]::GetDirectoryName($Path)
    if (-not (Test-Path -LiteralPath $parent -PathType Container)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    [System.IO.File]::WriteAllText($Path, $Content, $utf8NoBom)
}

if (Test-Path -LiteralPath $tempBase -PathType Container) {
    Remove-Item -LiteralPath $tempBase -Recurse -Force
}
New-Item -ItemType Directory -Path $tempBase -Force | Out-Null

try {
    # Initialization is idempotent and preserves existing governance.
    $project = Join-Path $tempBase "project"
    New-Item -ItemType Directory -Path $project -Force | Out-Null
    $firstInit = (& $initializer -ProjectRoot $project -ModuleRoots @("src/backend", "src/frontend")) | ConvertFrom-Json
    [System.IO.File]::AppendAllText((Join-Path $project "src/backend/AGENTS.md"), "`n- PRESERVE-ME`n", $utf8NoBom)
    $secondInit = (& $initializer -ProjectRoot $project -ModuleRoots @("src/backend", "src/frontend")) | ConvertFrom-Json
    $initOk = (Test-Path (Join-Path $project "AGENTS.md")) -and
              (Test-Path (Join-Path $project "src/backend/AGENTS.md")) -and
              (Test-Path (Join-Path $project ".codex/orchestration")) -and
              ([System.IO.File]::ReadAllText((Join-Path $project "src/backend/AGENTS.md")).Contains("PRESERVE-ME")) -and
              (@($secondInit.preserved) -contains "src/backend/AGENTS.md")
    Report-Test "V2 project initialization and preservation" $initOk

    # Valid module constraint update is audited and accepted.
    $taskDir = Join-Path $project ".codex/orchestration/maintain-backend"
    New-Item -ItemType Directory -Path (Join-Path $taskDir "workers") -Force | Out-Null
    $plan = @'
{
  "schema_version": 2,
  "task_slug": "maintain-backend",
  "max_concurrency": 1,
  "project_layout": {
    "allowed_roots": ["src/", "tests/", "docs/", "output/"],
    "project_constraints": ["AGENTS.md"]
  },
  "workers": [
    {
      "id": "backend",
      "cli": "antigravity",
      "role": "implementer",
      "task_path": ".codex/orchestration/maintain-backend/workers/backend.md",
      "model": "test-model",
      "depends_on": [],
      "write_scope": ["src/backend/"],
      "constraint_paths": ["AGENTS.md", "src/backend/AGENTS.md"],
      "timeout_minutes": 5
    },
    {
      "id": "acceptor",
      "cli": "antigravity",
      "role": "acceptor",
      "task_path": ".codex/orchestration/maintain-backend/workers/acceptor.md",
      "model": "test-model",
      "depends_on": ["backend"],
      "write_scope": [],
      "constraint_paths": ["AGENTS.md", "src/backend/AGENTS.md"],
      "timeout_minutes": 5
    }
  ]
}
'@
    $backendContract = @'
# Backend maintenance
<!-- FAKE_WORKER_CONFIG
{
  "status": "success",
  "changed_files": ["src/backend/AGENTS.md", "src/backend/app.js"],
  "constraint_updates": [{"path":"src/backend/AGENTS.md","summary":"Record API invariant","reason":"The maintained module now exposes a stable API"}],
  "write_files": [
    {"path":"src/backend/AGENTS.md","content":"# Module Constraints\n\n## Public interface\n- Keep the API stable.\n"},
    {"path":"src/backend/app.js","content":"module.exports = {};"}
  ]
}
-->
'@
    $acceptorContract = @'
# Acceptor
<!-- FAKE_WORKER_CONFIG
{"status":"success","changed_files":[],"constraint_updates":[]}
-->
'@
    Write-Text (Join-Path $taskDir "PLAN.json") $plan
    Write-Text (Join-Path $taskDir "workers/backend.md") $backendContract
    Write-Text (Join-Path $taskDir "workers/acceptor.md") $acceptorContract
    $validRun = (& $runner -ProjectRoot $project -TaskSlug "maintain-backend" -FakeAgyPath $fakeAgy) | ConvertFrom-Json
    $updateOk = $validRun.result_status -eq "success" -and
                $validRun.workers[0].constraint_updates.Count -eq 1 -and
                $validRun.workers[0].constraint_updates[0].path -eq "src/backend/AGENTS.md" -and
                (Test-Path (Join-Path $project $validRun.run_dir))
    Report-Test "V2 audited module constraint update" $updateOk "Status=$($validRun.result_status)"

    # Layout roots reject ad-hoc project-root product folders.
    $badLayout = $plan.Replace('"write_scope": ["src/backend/"]', '"write_scope": ["rogue-folder/"]')
    Write-Text (Join-Path $taskDir "PLAN.json") $badLayout
    $layoutRejected = $false
    try { & $validator -ProjectRoot $project -TaskSlug "maintain-backend" | Out-Null } catch { $layoutRejected = $_ -match "outside project_layout.allowed_roots" }
    Report-Test "V2 rejects unordered root-level product scope" $layoutRejected
    Write-Text (Join-Path $taskDir "PLAN.json") $plan

    # A constraint edit without constraint_updates is rejected.
    $undeclaredTask = Join-Path $project ".codex/orchestration/undeclared-constraint"
    New-Item -ItemType Directory -Path (Join-Path $undeclaredTask "workers") -Force | Out-Null
    $undeclaredPlan = $plan.Replace('maintain-backend', 'undeclared-constraint')
    $undeclaredContract = $backendContract.Replace('"constraint_updates": [{"path":"src/backend/AGENTS.md","summary":"Record API invariant","reason":"The maintained module now exposes a stable API"}]', '"constraint_updates": []').Replace('Keep the API stable.', 'Keep the API versioned.')
    Write-Text (Join-Path $undeclaredTask "PLAN.json") $undeclaredPlan
    Write-Text (Join-Path $undeclaredTask "workers/backend.md") $undeclaredContract
    Write-Text (Join-Path $undeclaredTask "workers/acceptor.md") $acceptorContract
    $undeclaredRun = (& $runner -ProjectRoot $project -TaskSlug "undeclared-constraint" -FakeAgyPath $fakeAgy) | ConvertFrom-Json
    $undeclaredRejected = $undeclaredRun.result_status -eq "blocked" -and $undeclaredRun.worker_counts.failed -eq 1 -and $undeclaredRun.worker_counts.skipped -eq 1
    Report-Test "V2 rejects undeclared constraint mutation" $undeclaredRejected "Status=$($undeclaredRun.result_status)"

    # Separate read-only runs never reuse a previous handoff.
    $isolationTask = Join-Path $project ".codex/orchestration/isolation"
    New-Item -ItemType Directory -Path (Join-Path $isolationTask "workers") -Force | Out-Null
    $isolationPlan = @'
{"schema_version":2,"task_slug":"isolation","max_concurrency":1,"project_layout":{"allowed_roots":["src/","tests/","docs/","output/"],"project_constraints":["AGENTS.md"]},"workers":[{"id":"acceptor","cli":"antigravity","role":"acceptor","task_path":".codex/orchestration/isolation/workers/acceptor.md","model":"test-model","depends_on":[],"write_scope":[],"constraint_paths":["AGENTS.md"],"timeout_minutes":5}]}
'@
    Write-Text (Join-Path $isolationTask "PLAN.json") $isolationPlan
    Write-Text (Join-Path $isolationTask "workers/acceptor.md") $acceptorContract
    $runA = (& $runner -ProjectRoot $project -TaskSlug "isolation" -FakeAgyPath $fakeAgy) | ConvertFrom-Json
    $runB = (& $runner -ProjectRoot $project -TaskSlug "isolation" -FakeAgyPath $fakeAgy) | ConvertFrom-Json
    $isolated = $runA.result_status -eq "success" -and $runB.result_status -eq "success" -and $runA.run_id -ne $runB.run_id -and $runA.run_dir -ne $runB.run_dir
    Report-Test "V2 unique run isolation" $isolated

    $runnerSource = [System.IO.File]::ReadAllText($runner)
    Report-Test "Runner contains no permission bypass" ($runnerSource.Contains("dangerously-skip-permissions") -eq $false)
} finally {
    if (Test-Path -LiteralPath $tempBase -PathType Container) {
        Remove-Item -LiteralPath $tempBase -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host "Passed: $passed; Failed: $failed"
if ($failed -gt 0) { exit 1 }
