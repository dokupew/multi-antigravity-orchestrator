[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$skillRoot = Split-Path $PSScriptRoot -Parent
$runner = Join-Path $skillRoot "scripts/run_multi_antigravity.ps1"
$validator = Join-Path $skillRoot "scripts/validate_multi_plan.ps1"
$initializer = Join-Path $skillRoot "scripts/initialize_multi_project.ps1"
$fakeAgy = Join-Path $PSScriptRoot "fake_agy.ps1"
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("multi-antigravity-tests-" + [Guid]::NewGuid().ToString("N"))
$passed = 0
$failed = 0

function Report-Test {
    param([string]$Name, [bool]$Success, [string]$Details = "")
    if ($Success) { $script:passed++; Write-Output "PASS: $Name" }
    else { $script:failed++; Write-Output "FAIL: $Name $Details" }
}

function Write-Utf8 {
    param([string]$Path, [string]$Content)
    $parent = Split-Path $Path -Parent
    if (-not (Test-Path -LiteralPath $parent -PathType Container)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Content, $utf8NoBom)
}

function Write-Json {
    param([string]$Path, [object]$Value)
    Write-Utf8 -Path $Path -Content ($Value | ConvertTo-Json -Depth 20)
}

function New-WorkerContract {
    param([string]$Id, [hashtable]$Config)
    $json = $Config | ConvertTo-Json -Depth 10 -Compress
    Write-Utf8 -Path (Join-Path $testRoot ".codex/orchestration/build/workers/$Id.md") -Content "# $Id`n<!-- FAKE_WORKER_CONFIG $json -->"
}

function New-Plan {
    param([hashtable]$BackendConfig, [hashtable]$FrontendConfig, [hashtable]$AcceptanceConfig)
    New-WorkerContract -Id "backend" -Config $BackendConfig
    New-WorkerContract -Id "frontend" -Config $FrontendConfig
    New-WorkerContract -Id "acceptance" -Config $AcceptanceConfig
    return [ordered]@{
        schema_version = 3
        task_slug = "build"
        max_concurrency = 2
        project_manifest = ".codex/orchestration/PROJECT.json"
        workers = @(
            [ordered]@{ id="backend"; cli="antigravity"; role="implementer"; task_path=".codex/orchestration/build/workers/backend.md"; model="test-model"; depends_on=@(); write_scope=@("src/backend/","tests/backend/"); module_ids=@("backend"); timeout_minutes=2 },
            [ordered]@{ id="frontend"; cli="antigravity"; role="implementer"; task_path=".codex/orchestration/build/workers/frontend.md"; model="test-model"; depends_on=@(); write_scope=@("src/frontend/","tests/frontend/"); module_ids=@("frontend"); timeout_minutes=2 },
            [ordered]@{ id="acceptance"; cli="antigravity"; role="acceptor"; task_path=".codex/orchestration/build/workers/acceptance.md"; model="test-model"; depends_on=@("backend","frontend"); write_scope=@("tests/acceptance/"); module_ids=@("acceptance"); timeout_minutes=2 }
        )
    }
}

$successBackend = @{ sleep_ms=800; status="success"; require_sandbox=$true; changed_files=@("src/backend/generated.txt"); write_files=@(@{path="src/backend/generated.txt";content="backend"}) }
$successFrontend = @{ sleep_ms=800; status="success"; require_sandbox=$true; changed_files=@("src/frontend/generated.txt"); write_files=@(@{path="src/frontend/generated.txt";content="frontend"}) }
$successAcceptance = @{ sleep_ms=100; status="success"; require_sandbox=$true; changed_files=@() }

try {
    $initializedRoot = Join-Path $testRoot "initialized-project"
    New-Item -ItemType Directory -Path $initializedRoot -Force | Out-Null
    & $initializer -ProjectRoot $initializedRoot -ModuleRoots @("src/backend") | Out-Null
    $initializedProjectRules = [System.IO.File]::ReadAllText((Join-Path $initializedRoot "AGENTS.md"), [System.Text.Encoding]::UTF8)
    $initializedModuleRules = [System.IO.File]::ReadAllText((Join-Path $initializedRoot "src/backend/AGENTS.md"), [System.Text.Encoding]::UTF8)
    Report-Test "Initializer copies maintained UTF-8 governance assets" ($initializedProjectRules -notmatch '^# Project Constraints' -and $initializedModuleRules -notmatch '^# Module Constraints')

    foreach ($dir in @("src/backend","src/frontend","tests/backend","tests/frontend","tests/acceptance",".codex/orchestration")) { New-Item -ItemType Directory -Path (Join-Path $testRoot $dir) -Force | Out-Null }
    Write-Utf8 -Path (Join-Path $testRoot "AGENTS.md") -Content "# Project constraints"
    Write-Utf8 -Path (Join-Path $testRoot "src/backend/AGENTS.md") -Content "# Backend constraints"
    Write-Utf8 -Path (Join-Path $testRoot "src/frontend/AGENTS.md") -Content "# Frontend constraints"
    Write-Utf8 -Path (Join-Path $testRoot "tests/acceptance/AGENTS.md") -Content "# Acceptance constraints"
    $manifest = [ordered]@{
        schema_version = 1
        allowed_roots = @("src/","tests/")
        project_constraints = @("AGENTS.md")
        modules = @(
            [ordered]@{ id="backend"; write_roots=@("src/backend/","tests/backend/"); constraints=@("src/backend/AGENTS.md") },
            [ordered]@{ id="frontend"; write_roots=@("src/frontend/","tests/frontend/"); constraints=@("src/frontend/AGENTS.md") },
            [ordered]@{ id="acceptance"; write_roots=@("tests/acceptance/"); constraints=@("tests/acceptance/AGENTS.md") }
        )
    }
    Write-Json -Path (Join-Path $testRoot ".codex/orchestration/PROJECT.json") -Value $manifest

    $plan = New-Plan -BackendConfig $successBackend -FrontendConfig $successFrontend -AcceptanceConfig $successAcceptance
    $planPath = Join-Path $testRoot ".codex/orchestration/build/PLAN.json"
    Write-Json -Path $planPath -Value $plan
    $validated = & $validator -ProjectRoot $testRoot -PlanPath $planPath -TaskSlug "build"
    Report-Test "Schema v3 plan derives module constraints" ($validated.schema_version -eq 3 -and @($validated.workers[0].resolved_constraint_paths).Count -eq 2)

    $result = (& $runner -ProjectRoot $testRoot -TaskSlug "build" -FakeAgyPath $fakeAgy) | ConvertFrom-Json
    Report-Test "Independent implementers overlap before acceptor" ($result.result_status -eq "success" -and $result.actual_max_concurrency -eq 2 -and $result.worker_counts.success -eq 3 -and $result.terminal_execution_mode -eq "sandbox")
    Report-Test "All product changes are reported" ($result.product_audit.changed_file_count -eq 2 -and $result.product_audit.violation_count -eq 0)
    $firstRun = [string]$result.run_id
    $second = (& $runner -ProjectRoot $testRoot -TaskSlug "build" -FakeAgyPath $fakeAgy) | ConvertFrom-Json
    Report-Test "Every run uses a unique handoff directory" ($second.run_id -ne $firstRun -and $second.result_status -eq "success")

    $safeSettingsPath = Join-Path $testRoot "safe-antigravity-settings.json"
    Write-Json -Path $safeSettingsPath -Value ([ordered]@{ permissions = [ordered]@{ allow = @("command(.\venv\Scripts\python.exe -B -m pytest -q tests/backend)") } })
    $hostBackend = @{ sleep_ms=100; status="success"; forbid_sandbox=$true; changed_files=@() }
    $hostFrontend = @{ sleep_ms=100; status="success"; forbid_sandbox=$true; changed_files=@() }
    $hostAcceptance = @{ sleep_ms=100; status="success"; forbid_sandbox=$true; changed_files=@() }
    $hostPlan = New-Plan -BackendConfig $hostBackend -FrontendConfig $hostFrontend -AcceptanceConfig $hostAcceptance
    Write-Json -Path $planPath -Value $hostPlan
    $hostResult = (& $runner -ProjectRoot $testRoot -TaskSlug "build" -FakeAgyPath $fakeAgy -AllowWindowsHostCommands -TestPermissionSettingsPath $safeSettingsPath) | ConvertFrom-Json
    Report-Test "Explicit Windows Host mode omits sandbox" ($hostResult.result_status -eq "success" -and $hostResult.terminal_execution_mode -eq "windows-host-explicit")

    $unsafeSettingsPath = Join-Path $testRoot "unsafe-antigravity-settings.json"
    $unsafeSettings = @(
        [ordered]@{ permissions = [ordered]@{ allow = @("command(*)") } },
        [ordered]@{ permissions = [ordered]@{ allow = @("command(.*)") } },
        [ordered]@{ permissions = [ordered]@{ allow = @("command(test-tool)", "unsandboxed(git)") } },
        [ordered]@{ permissions = [ordered]@{ allow = @("command(test-tool)", "escalate_admin()") } },
        [ordered]@{ toolPermission = "always-proceed"; permissions = [ordered]@{ allow = @("command(test-tool)") } },
        [ordered]@{ permissions = [ordered]@{ allow = @("write_file(src/)") } }
    )
    $runCountBeforeUnsafeChecks = @(Get-ChildItem -LiteralPath (Join-Path $testRoot ".codex/orchestration/build/runs") -Directory).Count
    $unsafeRejected = 0
    foreach ($unsafeSetting in $unsafeSettings) {
        Write-Json -Path $unsafeSettingsPath -Value $unsafeSetting
        try {
            & $runner -ProjectRoot $testRoot -TaskSlug "build" -FakeAgyPath $fakeAgy -AllowWindowsHostCommands -TestPermissionSettingsPath $unsafeSettingsPath | Out-Null
        } catch {
            $unsafeRejected++
        }
    }
    $runCountAfterUnsafeChecks = @(Get-ChildItem -LiteralPath (Join-Path $testRoot ".codex/orchestration/build/runs") -Directory).Count
    Report-Test "Unsafe Windows Host permissions fail before run creation" ($unsafeRejected -eq $unsafeSettings.Count -and $runCountBeforeUnsafeChecks -eq $runCountAfterUnsafeChecks)

    $failedFrontend = @{ sleep_ms=100; exit_code=9; status="blocked"; changed_files=@() }
    $failedPlan = New-Plan -BackendConfig $successBackend -FrontendConfig $failedFrontend -AcceptanceConfig $successAcceptance
    Write-Json -Path $planPath -Value $failedPlan
    $blocked = (& $runner -ProjectRoot $testRoot -TaskSlug "build" -FakeAgyPath $fakeAgy) | ConvertFrom-Json
    $acceptance = @($blocked.workers | Where-Object id -eq "acceptance")[0]
    Report-Test "Failed worker skips the dependent acceptor" ($blocked.result_status -eq "blocked" -and $acceptance.status -eq "skipped-dependency")

    $outsideBackend = @{ sleep_ms=100; status="success"; changed_files=@("src/frontend/outside.txt"); write_files=@(@{path="src/frontend/outside.txt";content="outside"}) }
    $outsidePlan = New-Plan -BackendConfig $outsideBackend -FrontendConfig $successFrontend -AcceptanceConfig $successAcceptance
    Write-Json -Path $planPath -Value $outsidePlan
    $outside = (& $runner -ProjectRoot $testRoot -TaskSlug "build" -FakeAgyPath $fakeAgy) | ConvertFrom-Json
    Report-Test "Out-of-scope and unreported changes block success" ($outside.result_status -eq "blocked" -and $outside.product_audit.violation_count -gt 0)

    $badConstraintBackend = @{ sleep_ms=100; status="success"; changed_files=@("src/backend/AGENTS.md"); constraint_updates=@(@{file="src/backend/AGENTS.md";description="wrong keys"}) }
    $badConstraintPlan = New-Plan -BackendConfig $badConstraintBackend -FrontendConfig $successFrontend -AcceptanceConfig $successAcceptance
    Write-Json -Path $planPath -Value $badConstraintPlan
    $badConstraint = (& $runner -ProjectRoot $testRoot -TaskSlug "build" -FakeAgyPath $fakeAgy) | ConvertFrom-Json
    $badConstraintAcceptance = @($badConstraint.workers | Where-Object id -eq "acceptance")[0]
    Report-Test "Malformed constraint update blocks dependents" ($badConstraint.result_status -eq "blocked" -and $badConstraintAcceptance.status -eq "skipped-dependency")

    $overlapPlan = New-Plan -BackendConfig $successBackend -FrontendConfig $successFrontend -AcceptanceConfig $successAcceptance
    $overlapPlan.workers[1].write_scope = @("src/backend/shared/")
    Write-Json -Path $planPath -Value $overlapPlan
    $overlapRejected = $false
    try { & $validator -ProjectRoot $testRoot -PlanPath $planPath -TaskSlug "build" | Out-Null } catch { $overlapRejected = $true }
    Report-Test "Invalid or overlapping scopes fail before launch" $overlapRejected
} finally {
    if (Test-Path -LiteralPath $testRoot -PathType Container) {
        $resolved = [System.IO.Path]::GetFullPath($testRoot)
        $tempPrefix = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath())
        if ($resolved.StartsWith($tempPrefix, [System.StringComparison]::OrdinalIgnoreCase)) { Remove-Item -LiteralPath $resolved -Recurse -Force }
    }
}

Write-Output "Multi tests: $passed passed, $failed failed"
if ($failed -gt 0) { exit 1 }
exit 0
