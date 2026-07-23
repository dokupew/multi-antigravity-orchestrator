[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$skillDir = Split-Path $PSScriptRoot -Parent
$runnerScript = Join-Path $skillDir "scripts/run_multi_antigravity.ps1"
$validatorScript = Join-Path $skillDir "scripts/validate_multi_plan.ps1"
$fakeAgyScript = Join-Path $PSScriptRoot "fake_agy.ps1"

# Temporary directory strictly inside the Skill folder under tests/temp/
$testTempBase = Join-Path $PSScriptRoot "temp"
if (Test-Path -LiteralPath $testTempBase -PathType Container) {
    Remove-Item -LiteralPath $testTempBase -Recurse -Force | Out-Null
}
New-Item -ItemType Directory -Path $testTempBase -Force | Out-Null

$testResults = [ordered]@{}
$totalPassed = 0
$totalFailed = 0

function Report-Test {
    param(
        [string]$Name,
        [bool]$Success,
        [string]$Details = ""
    )
    if ($Success) {
        $script:totalPassed++
        Write-Host "[PASS] $Name" -ForegroundColor Green
        if ($Details) { Write-Host "       $Details" -ForegroundColor Gray }
    } else {
        $script:totalFailed++
        Write-Host "[FAIL] $Name" -ForegroundColor Red
        if ($Details) { Write-Host "       $Details" -ForegroundColor Yellow }
    }
    $script:testResults[$Name] = @{
        success = $Success
        details = $Details
    }
}

try {
    # -------------------------------------------------------------------------
    # Scenario 1: Successful DAG Execution & Concurrency Test
    # -------------------------------------------------------------------------
    $s1Dir = Join-Path $testTempBase "scenario_1_dag"
    New-Item -ItemType Directory -Path "$s1Dir/specs/example-dag/workers" -Force | Out-Null
    New-Item -ItemType Directory -Path "$s1Dir/server" -Force | Out-Null
    New-Item -ItemType Directory -Path "$s1Dir/client" -Force | Out-Null

    $s1Plan = @"
{
  "schema_version": 1,
  "task_slug": "example-dag",
  "max_concurrency": 2,
  "workers": [
    {
      "id": "backend",
      "cli": "antigravity",
      "role": "implementer",
      "task_path": "specs/example-dag/workers/backend.md",
      "model": "gemini-3.6-flash-high",
      "depends_on": [],
      "write_scope": ["server/"],
      "timeout_minutes": 5
    },
    {
      "id": "frontend",
      "cli": "antigravity",
      "role": "implementer",
      "task_path": "specs/example-dag/workers/frontend.md",
      "model": "gemini-3.6-flash-high",
      "depends_on": [],
      "write_scope": ["client/"],
      "timeout_minutes": 5
    },
    {
      "id": "acceptor",
      "cli": "antigravity",
      "role": "acceptor",
      "task_path": "specs/example-dag/workers/acceptor.md",
      "model": "gemini-3.6-flash-high",
      "depends_on": ["backend", "frontend"],
      "write_scope": [],
      "timeout_minutes": 5
    }
  ]
}
"@
    [System.IO.File]::WriteAllText("$s1Dir/specs/example-dag/PLAN.json", $s1Plan, [System.Text.Encoding]::UTF8)

    $backendContract = @"
# Backend Contract
<!-- FAKE_WORKER_CONFIG
{
  "sleep_ms": 1000,
  "status": "success",
  "changed_files": ["server/api.js"],
  "write_files": [{"path": "server/api.js", "content": "module.exports = {};"}]
}
-->
"@
    $frontendContract = @"
# Frontend Contract
<!-- FAKE_WORKER_CONFIG
{
  "sleep_ms": 1000,
  "status": "success",
  "changed_files": ["client/app.js"],
  "write_files": [{"path": "client/app.js", "content": "console.log('ui');"}]
}
-->
"@
    $acceptorContract = @"
# Acceptor Contract
<!-- FAKE_WORKER_CONFIG
{
  "sleep_ms": 200,
  "status": "success",
  "changed_files": []
}
-->
"@
    [System.IO.File]::WriteAllText("$s1Dir/specs/example-dag/workers/backend.md", $backendContract, [System.Text.Encoding]::UTF8)
    [System.IO.File]::WriteAllText("$s1Dir/specs/example-dag/workers/frontend.md", $frontendContract, [System.Text.Encoding]::UTF8)
    [System.IO.File]::WriteAllText("$s1Dir/specs/example-dag/workers/acceptor.md", $acceptorContract, [System.Text.Encoding]::UTF8)

    $s1OutRaw = & $runnerScript -ProjectRoot $s1Dir -TaskSlug "example-dag" -FakeAgyPath $fakeAgyScript
    $s1Out = $s1OutRaw | ConvertFrom-Json
    $s1RunDir = Join-Path $s1Dir ([string]$s1Out.run_dir)

    $s1Success = ($s1Out.status -eq "success") -and
                 ($s1Out.actual_max_concurrency -eq 2) -and
                 (Test-Path "$s1RunDir/workers/backend/result.json") -and
                 (Test-Path "$s1RunDir/workers/frontend/result.json") -and
                 (Test-Path "$s1RunDir/workers/acceptor/result.json")

    Report-Test -Name "Scenario 1: DAG Execution & Concurrency" -Success $s1Success -Details "Status=$($s1Out.status), ActualMaxConcurrency=$($s1Out.actual_max_concurrency)"

    # -------------------------------------------------------------------------
    # Scenario 2: Rejection of Dependency Cycles
    # -------------------------------------------------------------------------
    $s2Dir = Join-Path $testTempBase "scenario_2_cycle"
    New-Item -ItemType Directory -Path "$s2Dir/specs/cycle/workers" -Force | Out-Null
    $s2Plan = @"
{
  "schema_version": 1,
  "task_slug": "cycle",
  "max_concurrency": 2,
  "workers": [
    {
      "id": "worker-a",
      "cli": "antigravity",
      "role": "implementer",
      "task_path": "specs/cycle/workers/worker-a.md",
      "model": "gemini-3.6-flash-high",
      "depends_on": ["worker-b"],
      "write_scope": ["a/"],
      "timeout_minutes": 5
    },
    {
      "id": "worker-b",
      "cli": "antigravity",
      "role": "acceptor",
      "task_path": "specs/cycle/workers/worker-b.md",
      "model": "gemini-3.6-flash-high",
      "depends_on": ["worker-a"],
      "write_scope": [],
      "timeout_minutes": 5
    }
  ]
}
"@
    [System.IO.File]::WriteAllText("$s2Dir/specs/cycle/PLAN.json", $s2Plan, [System.Text.Encoding]::UTF8)

    $s2Caught = $false
    try {
        & $validatorScript -ProjectRoot $s2Dir -TaskSlug "cycle" | Out-Null
    } catch {
        if ($_ -match "cycle detected") {
            $s2Caught = $true
        }
    }
    Report-Test -Name "Scenario 2: Rejection of Dependency Cycles" -Success $s2Caught -Details "Cycle rejection caught expected exception."

    # -------------------------------------------------------------------------
    # Scenario 3: Rejection of Overlapping Parallel Write Scopes
    # -------------------------------------------------------------------------
    $s3Dir = Join-Path $testTempBase "scenario_3_overlap"
    New-Item -ItemType Directory -Path "$s3Dir/specs/overlap/workers" -Force | Out-Null
    $s3Plan = @"
{
  "schema_version": 1,
  "task_slug": "overlap",
  "max_concurrency": 2,
  "workers": [
    {
      "id": "worker-a",
      "cli": "antigravity",
      "role": "implementer",
      "task_path": "specs/overlap/workers/worker-a.md",
      "model": "gemini-3.6-flash-high",
      "depends_on": [],
      "write_scope": ["shared/"],
      "timeout_minutes": 5
    },
    {
      "id": "worker-b",
      "cli": "antigravity",
      "role": "implementer",
      "task_path": "specs/overlap/workers/worker-b.md",
      "model": "gemini-3.6-flash-high",
      "depends_on": [],
      "write_scope": ["shared/subfolder/"],
      "timeout_minutes": 5
    },
    {
      "id": "acc",
      "cli": "antigravity",
      "role": "acceptor",
      "task_path": "specs/overlap/workers/acc.md",
      "model": "gemini-3.6-flash-high",
      "depends_on": ["worker-a", "worker-b"],
      "write_scope": [],
      "timeout_minutes": 5
    }
  ]
}
"@
    [System.IO.File]::WriteAllText("$s3Dir/specs/overlap/PLAN.json", $s3Plan, [System.Text.Encoding]::UTF8)

    $s3Caught = $false
    try {
        & $validatorScript -ProjectRoot $s3Dir -TaskSlug "overlap" | Out-Null
    } catch {
        if ($_ -match "Overlapping write scopes") {
            $s3Caught = $true
        }
    }
    Report-Test -Name "Scenario 3: Rejection of Overlapping Write Scopes" -Success $s3Caught -Details "Overlapping parallel write scope rejected."

    # -------------------------------------------------------------------------
    # Scenario 4: Rejection of Absolute / Traversal Paths
    # -------------------------------------------------------------------------
    $s4Dir = Join-Path $testTempBase "scenario_4_traversal"
    New-Item -ItemType Directory -Path "$s4Dir/specs/traversal/workers" -Force | Out-Null
    $s4Plan = @"
{
  "schema_version": 1,
  "task_slug": "traversal",
  "max_concurrency": 2,
  "workers": [
    {
      "id": "worker-a",
      "cli": "antigravity",
      "role": "implementer",
      "task_path": "specs/traversal/workers/worker-a.md",
      "model": "gemini-3.6-flash-high",
      "depends_on": [],
      "write_scope": ["../outside/"],
      "timeout_minutes": 5
    },
    {
      "id": "acc",
      "cli": "antigravity",
      "role": "acceptor",
      "task_path": "specs/traversal/workers/acc.md",
      "model": "gemini-3.6-flash-high",
      "depends_on": ["worker-a"],
      "write_scope": [],
      "timeout_minutes": 5
    }
  ]
}
"@
    [System.IO.File]::WriteAllText("$s4Dir/specs/traversal/PLAN.json", $s4Plan, [System.Text.Encoding]::UTF8)

    $s4Caught = $false
    try {
        & $validatorScript -ProjectRoot $s4Dir -TaskSlug "traversal" | Out-Null
    } catch {
        if ($_ -match "parent traversal") {
            $s4Caught = $true
        }
    }
    Report-Test -Name "Scenario 4: Rejection of Traversal Paths" -Success $s4Caught -Details "Traversal path rejected."

    # -------------------------------------------------------------------------
    # Scenario 5: Rejection of Unknown CLI Types
    # -------------------------------------------------------------------------
    $s5Dir = Join-Path $testTempBase "scenario_5_cli"
    New-Item -ItemType Directory -Path "$s5Dir/specs/badcli/workers" -Force | Out-Null
    $s5Plan = @"
{
  "schema_version": 1,
  "task_slug": "badcli",
  "max_concurrency": 1,
  "workers": [
    {
      "id": "worker-a",
      "cli": "custom-bash",
      "role": "implementer",
      "task_path": "specs/badcli/workers/worker-a.md",
      "model": "gemini-3.6-flash-high",
      "depends_on": [],
      "write_scope": ["src/"],
      "timeout_minutes": 5
    }
  ]
}
"@
    [System.IO.File]::WriteAllText("$s5Dir/specs/badcli/PLAN.json", $s5Plan, [System.Text.Encoding]::UTF8)

    $s5Caught = $false
    try {
        & $validatorScript -ProjectRoot $s5Dir -TaskSlug "badcli" | Out-Null
    } catch {
        if ($_ -match "Unsupported CLI type") {
            $s5Caught = $true
        }
    }
    Report-Test -Name "Scenario 5: Rejection of Unknown CLI Types" -Success $s5Caught -Details "Unknown CLI type rejected."

    # -------------------------------------------------------------------------
    # Scenario 6: Rejection of Missing / Oversized Reports
    # -------------------------------------------------------------------------
    $s6Dir = Join-Path $testTempBase "scenario_6_oversized_report"
    New-Item -ItemType Directory -Path "$s6Dir/specs/oversized/workers" -Force | Out-Null
    $s6Plan = @"
{
  "schema_version": 1,
  "task_slug": "oversized",
  "max_concurrency": 1,
  "workers": [
    {
      "id": "worker-a",
      "cli": "antigravity",
      "role": "implementer",
      "task_path": "specs/oversized/workers/worker-a.md",
      "model": "gemini-3.6-flash-high",
      "depends_on": [],
      "write_scope": ["src/"],
      "timeout_minutes": 5
    },
    {
      "id": "acc",
      "cli": "antigravity",
      "role": "acceptor",
      "task_path": "specs/oversized/workers/acc.md",
      "model": "gemini-3.6-flash-high",
      "depends_on": ["worker-a"],
      "write_scope": [],
      "timeout_minutes": 5
    }
  ]
}
"@
    [System.IO.File]::WriteAllText("$s6Dir/specs/oversized/PLAN.json", $s6Plan, [System.Text.Encoding]::UTF8)

    $oversizedContract = @"
# Oversized Contract
<!-- FAKE_WORKER_CONFIG
{
  "sleep_ms": 100,
  "status": "success",
  "oversized_report": true
}
-->
"@
    $accContract = "# Acc"
    [System.IO.File]::WriteAllText("$s6Dir/specs/oversized/workers/worker-a.md", $oversizedContract, [System.Text.Encoding]::UTF8)
    [System.IO.File]::WriteAllText("$s6Dir/specs/oversized/workers/acc.md", $accContract, [System.Text.Encoding]::UTF8)

    $s6OutRaw = & $runnerScript -ProjectRoot $s6Dir -TaskSlug "oversized" -FakeAgyPath $fakeAgyScript
    $s6Out = $s6OutRaw | ConvertFrom-Json
    $s6Passed = ($s6Out.status -eq "blocked") -and ($s6Out.worker_counts.skipped -eq 1)

    Report-Test -Name "Scenario 6: Rejection of Oversized Reports" -Success $s6Passed -Details "Status=$($s6Out.status), Skipped=$($s6Out.worker_counts.skipped)"

    # -------------------------------------------------------------------------
    # Scenario 7: Rejection of Changed Files Outside Scope
    # -------------------------------------------------------------------------
    $s7Dir = Join-Path $testTempBase "scenario_7_out_of_scope"
    New-Item -ItemType Directory -Path "$s7Dir/specs/outofscope/workers" -Force | Out-Null
    $s7Plan = @"
{
  "schema_version": 1,
  "task_slug": "outofscope",
  "max_concurrency": 1,
  "workers": [
    {
      "id": "worker-a",
      "cli": "antigravity",
      "role": "implementer",
      "task_path": "specs/outofscope/workers/worker-a.md",
      "model": "gemini-3.6-flash-high",
      "depends_on": [],
      "write_scope": ["src/"],
      "timeout_minutes": 5
    },
    {
      "id": "acc",
      "cli": "antigravity",
      "role": "acceptor",
      "task_path": "specs/outofscope/workers/acc.md",
      "model": "gemini-3.6-flash-high",
      "depends_on": ["worker-a"],
      "write_scope": [],
      "timeout_minutes": 5
    }
  ]
}
"@
    [System.IO.File]::WriteAllText("$s7Dir/specs/outofscope/PLAN.json", $s7Plan, [System.Text.Encoding]::UTF8)

    $outOfScopeContract = @"
# Out of Scope Contract
<!-- FAKE_WORKER_CONFIG
{
  "sleep_ms": 100,
  "status": "success",
  "changed_files": ["unauthorized/file.txt"]
}
-->
"@
    [System.IO.File]::WriteAllText("$s7Dir/specs/outofscope/workers/worker-a.md", $outOfScopeContract, [System.Text.Encoding]::UTF8)
    [System.IO.File]::WriteAllText("$s7Dir/specs/outofscope/workers/acc.md", "# Acc", [System.Text.Encoding]::UTF8)

    $s7OutRaw = & $runnerScript -ProjectRoot $s7Dir -TaskSlug "outofscope" -FakeAgyPath $fakeAgyScript
    $s7Out = $s7OutRaw | ConvertFrom-Json
    $s7Passed = ($s7Out.status -eq "blocked") -and ($s7Out.worker_counts.skipped -eq 1)

    Report-Test -Name "Scenario 7: Rejection of Changed Files Outside Scope" -Success $s7Passed -Details "Status=$($s7Out.status)"

    # -------------------------------------------------------------------------
    # Scenario 8: Rejection of Contract Mutation
    # -------------------------------------------------------------------------
    $s8Dir = Join-Path $testTempBase "scenario_8_mutation"
    New-Item -ItemType Directory -Path "$s8Dir/specs/mutation/workers" -Force | Out-Null
    $s8Plan = @"
{
  "schema_version": 1,
  "task_slug": "mutation",
  "max_concurrency": 1,
  "workers": [
    {
      "id": "worker-a",
      "cli": "antigravity",
      "role": "implementer",
      "task_path": "specs/mutation/workers/worker-a.md",
      "model": "gemini-3.6-flash-high",
      "depends_on": [],
      "write_scope": ["src/"],
      "timeout_minutes": 5
    },
    {
      "id": "acc",
      "cli": "antigravity",
      "role": "acceptor",
      "task_path": "specs/mutation/workers/acc.md",
      "model": "gemini-3.6-flash-high",
      "depends_on": ["worker-a"],
      "write_scope": [],
      "timeout_minutes": 5
    }
  ]
}
"@
    [System.IO.File]::WriteAllText("$s8Dir/specs/mutation/PLAN.json", $s8Plan, [System.Text.Encoding]::UTF8)

    $mutationContract = @"
# Mutation Contract
<!-- FAKE_WORKER_CONFIG
{
  "sleep_ms": 100,
  "status": "success",
  "mutate_contract": true
}
-->
"@
    [System.IO.File]::WriteAllText("$s8Dir/specs/mutation/workers/worker-a.md", $mutationContract, [System.Text.Encoding]::UTF8)
    [System.IO.File]::WriteAllText("$s8Dir/specs/mutation/workers/acc.md", "# Acc", [System.Text.Encoding]::UTF8)

    $s8OutRaw = & $runnerScript -ProjectRoot $s8Dir -TaskSlug "mutation" -FakeAgyPath $fakeAgyScript
    $s8Out = $s8OutRaw | ConvertFrom-Json
    $s8Passed = ($s8Out.status -eq "blocked") -and ($s8Out.worker_counts.skipped -eq 1)

    Report-Test -Name "Scenario 8: Rejection of Contract Mutation" -Success $s8Passed -Details "Status=$($s8Out.status)"

    # -------------------------------------------------------------------------
    # Scenario 9: Worker Timeout Kills Process Tree & Skips Dependents
    # -------------------------------------------------------------------------
    $s9Dir = Join-Path $testTempBase "scenario_9_timeout"
    New-Item -ItemType Directory -Path "$s9Dir/specs/timeout/workers" -Force | Out-Null
    $s9Plan = @"
{
  "schema_version": 1,
  "task_slug": "timeout",
  "max_concurrency": 1,
  "workers": [
    {
      "id": "worker-a",
      "cli": "antigravity",
      "role": "implementer",
      "task_path": "specs/timeout/workers/worker-a.md",
      "model": "gemini-3.6-flash-high",
      "depends_on": [],
      "write_scope": ["src/"],
      "timeout_minutes": 1
    },
    {
      "id": "acc",
      "cli": "antigravity",
      "role": "acceptor",
      "task_path": "specs/timeout/workers/acc.md",
      "model": "gemini-3.6-flash-high",
      "depends_on": ["worker-a"],
      "write_scope": [],
      "timeout_minutes": 5
    }
  ]
}
"@
    [System.IO.File]::WriteAllText("$s9Dir/specs/timeout/PLAN.json", $s9Plan, [System.Text.Encoding]::UTF8)

    $timeoutContract = @"
# Timeout Contract
<!-- FAKE_WORKER_CONFIG
{
  "hang": true
}
-->
"@
    [System.IO.File]::WriteAllText("$s9Dir/specs/timeout/workers/worker-a.md", $timeoutContract, [System.Text.Encoding]::UTF8)
    [System.IO.File]::WriteAllText("$s9Dir/specs/timeout/workers/acc.md", "# Acc", [System.Text.Encoding]::UTF8)

    # Inject temporary short timeout override for testing speed (e.g. 2s)
    # We test with timeout_minutes = 1 in plan, but runner handles timeout.
    # To avoid waiting 60s in automated test, let's pass a fast timeout or modify timeout check in runner if needed,
    # or test hang with fast check.
    $s9OutRaw = & $runnerScript -ProjectRoot $s9Dir -TaskSlug "timeout" -FakeAgyPath $fakeAgyScript -TestTimeoutSeconds 2
    $s9Out = $s9OutRaw | ConvertFrom-Json
    $s9Passed = ($s9Out.status -eq "blocked") -and ($s9Out.worker_counts.timed_out -eq 1) -and ($s9Out.worker_counts.skipped -eq 1)

    Report-Test -Name "Scenario 9: Worker Timeout & Skipped Dependents" -Success $s9Passed -Details "Status=$($s9Out.status), TimedOut=$($s9Out.worker_counts.timed_out), Skipped=$($s9Out.worker_counts.skipped)"

} finally {
    # Cleanup test temporary directory
    if (Test-Path -LiteralPath $testTempBase -PathType Container) {
        Remove-Item -LiteralPath $testTempBase -Recurse -Force -ErrorAction SilentlyContinue | Out-Null
    }
}

# -------------------------------------------------------------------------
# Scenario 10: Check Active Processes Cleanup
# -------------------------------------------------------------------------
$lingeringProcs = try {
    Get-Process -Name "powershell*", "pwsh*" -ErrorAction SilentlyContinue | Where-Object {
        try { $_.CommandLine -like "*fake_agy.ps1*" } catch { $false }
    }
} catch { $null }
$procCount = @($lingeringProcs).Count
$noLingering = ($procCount -eq 0)
Report-Test -Name "Scenario 10: Process Cleanup Check" -Success $noLingering -Details "Lingering fake_agy processes count: $procCount"

Write-Host ""
Write-Host "=========================================="
Write-Host "Total Tests: $($totalPassed + $totalFailed)"
Write-Host "Passed: $totalPassed" -ForegroundColor Green
$failColor = if ($totalFailed -gt 0) { "Red" } else { "Green" }
Write-Host "Failed: $totalFailed" -ForegroundColor $failColor
Write-Host "=========================================="

if ($totalFailed -gt 0) {
    exit 1
}
exit 0
