[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$skillDir = Split-Path $PSScriptRoot -Parent
$runner = Join-Path $skillDir "scripts/run_multi_antigravity.ps1"
$validator = Join-Path $skillDir "scripts/validate_multi_plan.ps1"
$initializer = Join-Path $skillDir "scripts/initialize_multi_project.ps1"
$fakeAgy = Join-Path $PSScriptRoot "fake_agy.ps1"
$tempBase = Join-Path $PSScriptRoot "temp-v3"
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$passed = 0
$failed = 0

function Report-Test {
    param([string]$Name, [bool]$Success, [string]$Details = "")
    if ($Success) { $script:passed++; Write-Host "[PASS] $Name" -ForegroundColor Green }
    else { $script:failed++; Write-Host "[FAIL] $Name" -ForegroundColor Red }
    if ($Details) { Write-Host "       $Details" -ForegroundColor Gray }
}

function Write-Text {
    param([string]$Path, [string]$Content)
    $parent = [System.IO.Path]::GetDirectoryName($Path)
    if (-not (Test-Path -LiteralPath $parent -PathType Container)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Content, $utf8NoBom)
}

function New-V3PlanText {
    param([string]$TaskSlug, [string]$BackendScope = "src/backend/", [string]$BackendModules = '["backend"]')
@"
{
  "schema_version": 3,
  "task_slug": "$TaskSlug",
  "max_concurrency": 2,
  "project_manifest": ".codex/orchestration/PROJECT.json",
  "workers": [
    {
      "id": "backend",
      "cli": "antigravity",
      "role": "implementer",
      "task_path": ".codex/orchestration/$TaskSlug/workers/backend.md",
      "model": "test-model",
      "depends_on": [],
      "write_scope": ["$BackendScope"],
      "module_ids": $BackendModules,
      "timeout_minutes": 5
    },
    {
      "id": "frontend",
      "cli": "antigravity",
      "role": "implementer",
      "task_path": ".codex/orchestration/$TaskSlug/workers/frontend.md",
      "model": "test-model",
      "depends_on": [],
      "write_scope": ["src/frontend/"],
      "module_ids": ["frontend"],
      "timeout_minutes": 5
    },
    {
      "id": "acceptor",
      "cli": "antigravity",
      "role": "acceptor",
      "task_path": ".codex/orchestration/$TaskSlug/workers/acceptor.md",
      "model": "test-model",
      "depends_on": ["backend", "frontend"],
      "write_scope": [],
      "module_ids": ["backend", "frontend"],
      "timeout_minutes": 5
    }
  ]
}
"@
}

$backendContract = @'
# Backend
<!-- FAKE_WORKER_CONFIG
{
  "sleep_ms": 400,
  "status": "success",
  "changed_files": ["src/backend/app.js"],
  "constraint_updates": [],
  "token_usage": {"input_tokens":100,"cached_input_tokens":80,"output_tokens":20,"reasoning_output_tokens":5,"total_tokens":120,"source":"client"},
  "write_files": [{"path":"src/backend/app.js","content":"module.exports = {};"}]
}
-->
'@

$frontendContract = @'
# Frontend
<!-- FAKE_WORKER_CONFIG
{
  "sleep_ms": 400,
  "status": "success",
  "changed_files": ["src/frontend/app.js"],
  "constraint_updates": [],
  "write_files": [{"path":"src/frontend/app.js","content":"console.log('ui');"}]
}
-->
'@

$acceptorContract = @'
# Acceptor
<!-- FAKE_WORKER_CONFIG
{
  "status": "success",
  "changed_files": [],
  "constraint_updates": [],
  "token_usage": {"input_tokens":50,"cached_input_tokens":40,"output_tokens":10,"reasoning_output_tokens":2,"total_tokens":60,"source":"client"}
}
-->
'@

if (Test-Path -LiteralPath $tempBase -PathType Container) { Remove-Item -LiteralPath $tempBase -Recurse -Force }
New-Item -ItemType Directory -Path $tempBase -Force | Out-Null

try {
    $project = Join-Path $tempBase "project"
    New-Item -ItemType Directory -Path $project -Force | Out-Null
    $init = (& $initializer -ProjectRoot $project -ModuleRoots @("src/backend", "src/frontend")) | ConvertFrom-Json
    $manifestPath = Join-Path $project ".codex/orchestration/PROJECT.json"
    $manifest = [System.IO.File]::ReadAllText($manifestPath) | ConvertFrom-Json
    $manifestOk = $manifest.schema_version -eq 1 -and @($manifest.modules).Count -eq 2 -and @($manifest.modules | Where-Object id -eq "backend").Count -eq 1
    Report-Test "V3 initializer creates durable project manifest" $manifestOk

    $mergeInit = (& $initializer -ProjectRoot $project -ModuleRoots @("src/backend", "src/frontend", "src/analytics")) | ConvertFrom-Json
    $mergedManifest = [System.IO.File]::ReadAllText($manifestPath) | ConvertFrom-Json
    $mergeOk = @($mergedManifest.modules).Count -eq 3 -and @($mergedManifest.modules | Where-Object id -eq "analytics").Count -eq 1 -and @($mergeInit.updated) -contains ".codex/orchestration/PROJECT.json"
    Report-Test "V3 initializer safely registers a later module" $mergeOk

    $taskSlug = "v3-success"
    $taskDir = Join-Path $project ".codex/orchestration/$taskSlug"
    Write-Text (Join-Path $taskDir "PLAN.json") (New-V3PlanText -TaskSlug $taskSlug)
    Write-Text (Join-Path $taskDir "workers/backend.md") $backendContract
    Write-Text (Join-Path $taskDir "workers/frontend.md") $frontendContract
    Write-Text (Join-Path $taskDir "workers/acceptor.md") $acceptorContract
    $manifestHashBefore = (Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash
    $successRun = (& $runner -ProjectRoot $project -TaskSlug $taskSlug -FakeAgyPath $fakeAgy) | ConvertFrom-Json
    $manifestHashAfter = (Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash
    $successOk = $successRun.result_status -eq "success" -and
                 $successRun.actual_max_concurrency -eq 2 -and
                 $successRun.token_usage.known_workers -eq 2 -and
                 $successRun.token_usage.unknown_workers -eq 1 -and
                 $successRun.token_usage.total_tokens -eq 180 -and
                 [string]$successRun.project_manifest_sha256 -eq $manifestHashBefore.ToLowerInvariant() -and
                 $manifestHashBefore -eq $manifestHashAfter
    Report-Test "V3 manifest-derived execution and token aggregation" $successOk "Status=$($successRun.result_status), Tokens=$($successRun.token_usage.total_tokens)"

    $scopeMismatchSlug = "v3-scope-mismatch"
    $scopeMismatchDir = Join-Path $project ".codex/orchestration/$scopeMismatchSlug"
    Write-Text (Join-Path $scopeMismatchDir "PLAN.json") (New-V3PlanText -TaskSlug $scopeMismatchSlug -BackendScope "src/frontend/")
    Write-Text (Join-Path $scopeMismatchDir "workers/backend.md") $backendContract
    Write-Text (Join-Path $scopeMismatchDir "workers/frontend.md") $frontendContract
    Write-Text (Join-Path $scopeMismatchDir "workers/acceptor.md") $acceptorContract
    $scopeRejected = $false
    try { & $validator -ProjectRoot $project -TaskSlug $scopeMismatchSlug | Out-Null } catch { $scopeRejected = $_ -match "not owned by its module_ids" }
    Report-Test "V3 rejects module ownership mismatch" $scopeRejected

    Write-Text (Join-Path $project "src/backend/deep/AGENTS.md") "# Deep constraints`n"
    $ancestorSlug = "v3-ancestor"
    $ancestorDir = Join-Path $project ".codex/orchestration/$ancestorSlug"
    Write-Text (Join-Path $ancestorDir "PLAN.json") (New-V3PlanText -TaskSlug $ancestorSlug -BackendScope "src/backend/deep/")
    Write-Text (Join-Path $ancestorDir "workers/backend.md") $backendContract
    Write-Text (Join-Path $ancestorDir "workers/frontend.md") $frontendContract
    Write-Text (Join-Path $ancestorDir "workers/acceptor.md") $acceptorContract
    $ancestorRejected = $false
    try { & $validator -ProjectRoot $project -TaskSlug $ancestorSlug | Out-Null } catch { $ancestorRejected = $_ -match "omits ancestor constraint" }
    Report-Test "V3 rejects omitted ancestor AGENTS.md" $ancestorRejected

    $badTokenSlug = "v3-bad-token"
    $badTokenDir = Join-Path $project ".codex/orchestration/$badTokenSlug"
    Write-Text (Join-Path $badTokenDir "PLAN.json") (New-V3PlanText -TaskSlug $badTokenSlug)
    $badTokenBackend = $backendContract.Replace('"total_tokens":120', '"total_tokens":999')
    Write-Text (Join-Path $badTokenDir "workers/backend.md") $badTokenBackend
    Write-Text (Join-Path $badTokenDir "workers/frontend.md") $frontendContract
    Write-Text (Join-Path $badTokenDir "workers/acceptor.md") $acceptorContract
    $badTokenRun = (& $runner -ProjectRoot $project -TaskSlug $badTokenSlug -FakeAgyPath $fakeAgy) | ConvertFrom-Json
    $badTokenRejected = $badTokenRun.result_status -eq "blocked" -and $badTokenRun.worker_counts.failed -eq 1 -and $badTokenRun.worker_counts.skipped -eq 1
    Report-Test "V3 rejects inconsistent token usage" $badTokenRejected

    $mutationSlug = "v3-manifest-mutation"
    $mutationDir = Join-Path $project ".codex/orchestration/$mutationSlug"
    Write-Text (Join-Path $mutationDir "PLAN.json") (New-V3PlanText -TaskSlug $mutationSlug)
    $mutationBackend = @"
# Mutate manifest
<!-- FAKE_WORKER_CONFIG
{
  "status":"success",
  "changed_files":[],
  "constraint_updates":[],
  "mutate_manifest":true
}
-->
"@
    Write-Text (Join-Path $mutationDir "workers/backend.md") $mutationBackend
    Write-Text (Join-Path $mutationDir "workers/frontend.md") $frontendContract
    Write-Text (Join-Path $mutationDir "workers/acceptor.md") $acceptorContract
    $mutationRun = (& $runner -ProjectRoot $project -TaskSlug $mutationSlug -FakeAgyPath $fakeAgy) | ConvertFrom-Json
    $mutationRejected = $mutationRun.result_status -eq "blocked" -and $mutationRun.worker_counts.failed -ge 1
    Report-Test "V3 rejects project manifest mutation" $mutationRejected
} finally {
    if (Test-Path -LiteralPath $tempBase -PathType Container) { Remove-Item -LiteralPath $tempBase -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host "Passed: $passed; Failed: $failed"
if ($failed -gt 0) { exit 1 }
