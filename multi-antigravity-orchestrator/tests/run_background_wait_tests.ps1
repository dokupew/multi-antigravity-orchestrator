[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$skillDir = Split-Path $PSScriptRoot -Parent
$initializer = Join-Path $skillDir "scripts/initialize_multi_project.ps1"
$runner = Join-Path $skillDir "scripts/run_multi_antigravity.ps1"
$starter = Join-Path $skillDir "scripts/start_multi_antigravity_background.ps1"
$checker = Join-Path $skillDir "scripts/check_multi_antigravity_background.ps1"
$fakeAgy = Join-Path $PSScriptRoot "fake_agy.ps1"
$tempBase = Join-Path $PSScriptRoot "temp-background"
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$passed = 0
$failed = 0
$backgroundPid = $null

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

if (Test-Path -LiteralPath $tempBase -PathType Container) { Remove-Item -LiteralPath $tempBase -Recurse -Force }
New-Item -ItemType Directory -Path $tempBase -Force | Out-Null

try {
    $project = Join-Path $tempBase "project"
    New-Item -ItemType Directory -Path $project -Force | Out-Null
    & $initializer -ProjectRoot $project -ModuleRoots @("src/app") | Out-Null

    $taskSlug = "background-success"
    $taskDir = Join-Path $project ".codex/orchestration/$taskSlug"
    $plan = @"
{
  "schema_version": 3,
  "task_slug": "$taskSlug",
  "max_concurrency": 1,
  "project_manifest": ".codex/orchestration/PROJECT.json",
  "workers": [
    {
      "id": "app",
      "cli": "antigravity",
      "role": "implementer",
      "task_path": ".codex/orchestration/$taskSlug/workers/app.md",
      "model": "test-model",
      "depends_on": [],
      "write_scope": ["src/app/"],
      "module_ids": ["app"],
      "timeout_minutes": 5
    },
    {
      "id": "acceptor",
      "cli": "antigravity",
      "role": "acceptor",
      "task_path": ".codex/orchestration/$taskSlug/workers/acceptor.md",
      "model": "test-model",
      "depends_on": ["app"],
      "write_scope": [],
      "module_ids": ["app"],
      "timeout_minutes": 5
    }
  ]
}
"@
    $appContract = @'
# App
<!-- FAKE_WORKER_CONFIG
{
  "sleep_ms": 2500,
  "status": "success",
  "changed_files": ["src/app/app.js"],
  "constraint_updates": [],
  "write_files": [{"path":"src/app/app.js","content":"ok"}]
}
-->
'@
    $acceptorContract = @'
# Acceptor
<!-- FAKE_WORKER_CONFIG
{
  "sleep_ms": 100,
  "status": "success",
  "changed_files": [],
  "constraint_updates": []
}
-->
'@
    Write-Text (Join-Path $taskDir "PLAN.json") $plan
    Write-Text (Join-Path $taskDir "workers/app.md") $appContract
    Write-Text (Join-Path $taskDir "workers/acceptor.md") $acceptorContract

    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $startResult = (& $starter -ProjectRoot $project -TaskSlug $taskSlug -FakeAgyPath $fakeAgy) | ConvertFrom-Json
    $watch.Stop()
    $backgroundPid = [int]$startResult.pid
    $startOk = $startResult.status -eq "running" -and $watch.Elapsed.TotalSeconds -lt 2 -and $startResult.run_id -match '^[0-9]{8}T[0-9]{9}Z-[a-f0-9]{8}$'
    Report-Test "Background start returns promptly with canonical identity" $startOk "Elapsed=$([Math]::Round($watch.Elapsed.TotalSeconds, 2))s, Run=$($startResult.run_id)"

    $firstStatus = (& $checker -ProjectRoot $project -TaskSlug $taskSlug) | ConvertFrom-Json
    Report-Test "One-shot check reports running without logs" ($firstStatus.status -eq "running" -and -not ($firstStatus.PSObject.Properties.Name -contains "stdout_log"))

    $duplicateRejected = $false
    try { & $starter -ProjectRoot $project -TaskSlug $taskSlug -FakeAgyPath $fakeAgy | Out-Null } catch { $duplicateRejected = $_ -match "still active" }
    Report-Test "Duplicate active background launch is rejected" $duplicateRejected

    $terminalStatus = $null
    $deadline = (Get-Date).AddSeconds(20)
    do {
        Start-Sleep -Milliseconds 250
        $terminalStatus = (& $checker -ProjectRoot $project -TaskSlug $taskSlug) | ConvertFrom-Json
    } while ($terminalStatus.status -eq "running" -and (Get-Date) -lt $deadline)
    $terminalResult = if ($terminalStatus.status -eq "terminal") { [string]$terminalStatus.signal.result_status } else { "unavailable" }
    $terminalOk = $terminalStatus.status -eq "terminal" -and $terminalResult -eq "success" -and $terminalStatus.signal.run_id -eq $startResult.run_id
    Report-Test "One-shot status reaches terminal aggregate" $terminalOk "Status=$($terminalStatus.status), Result=$terminalResult"

    $exitDeadline = (Get-Date).AddSeconds(5)
    do {
        $backgroundAlive = $null -ne (Get-Process -Id $backgroundPid -ErrorAction SilentlyContinue)
        if ($backgroundAlive) { Start-Sleep -Milliseconds 100 }
    } while ($backgroundAlive -and (Get-Date) -lt $exitDeadline)
    Report-Test "Background supervisor exits after terminal signal" (-not $backgroundAlive)

    $staleRejected = $false
    try { & $runner -ProjectRoot $project -TaskSlug $taskSlug -RunId $startResult.run_id -FakeAgyPath $fakeAgy | Out-Null } catch { $staleRejected = $_ -match "stale handoff reuse" }
    Report-Test "Caller-supplied run ID cannot reuse an existing run" $staleRejected

    $deadRunId = (Get-Date).ToUniversalTime().ToString("yyyyMMddTHHmmssfffZ") + "-deadbeef"
    $secretMarker = "RAW-LOG-MUST-NOT-BE-RETURNED"
    $stdoutRel = ".codex/orchestration/$taskSlug/background/$deadRunId.stdout.log"
    $stderrRel = ".codex/orchestration/$taskSlug/background/$deadRunId.stderr.log"
    Write-Text (Join-Path $project $stdoutRel) $secretMarker
    Write-Text (Join-Path $project $stderrRel) $secretMarker
    $deadRecord = [ordered]@{
        schema_version = 1
        event = "multi-antigravity-background-run"
        status = "running"
        task_slug = $taskSlug
        run_id = $deadRunId
        pid = 2147483000
        started_at_utc = [DateTimeOffset]::UtcNow.AddMinutes(-1).ToString("o")
        run_dir = ".codex/orchestration/$taskSlug/runs/$deadRunId"
        signal_path = ".codex/orchestration/$taskSlug/runs/$deadRunId/multi-signal.json"
        stdout_log = $stdoutRel
        stderr_log = $stderrRel
    }
    Write-Text (Join-Path $taskDir "active-run.json") ($deadRecord | ConvertTo-Json -Compress)
    $deadRaw = & $checker -ProjectRoot $project -TaskSlug $taskSlug
    $deadStatus = $deadRaw | ConvertFrom-Json
    $deadOk = $deadStatus.status -eq "failed" -and $deadStatus.reason -eq "supervisor-exited-without-terminal-signal" -and $deadRaw -notmatch $secretMarker
    Report-Test "Dead supervisor returns compact paths without log content" $deadOk

    $scriptText = Get-ChildItem (Join-Path $skillDir "scripts") -File -Filter *.ps1 | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }
    Report-Test "Background implementation contains no permission bypass" (($scriptText -join "`n") -notmatch [regex]::Escape("--dangerously-skip-permissions"))
} finally {
    if ($null -ne $backgroundPid) {
        Stop-Process -Id $backgroundPid -Force -ErrorAction SilentlyContinue
    }
    if (Test-Path -LiteralPath $tempBase -PathType Container) { Remove-Item -LiteralPath $tempBase -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host "Passed: $passed; Failed: $failed"
if ($failed -gt 0) { exit 1 }
