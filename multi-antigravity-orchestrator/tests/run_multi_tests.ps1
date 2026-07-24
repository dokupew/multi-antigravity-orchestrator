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
    $commands = if ($Config.ContainsKey("verification_commands")) { @($Config.verification_commands) } else { @(".\venv\Scripts\python.exe -B -m pytest -q tests\$Id") }
    $fence = '```'
    $content = "# $Id`n<!-- FAKE_WORKER_CONFIG $json -->`n`n## Verification`n`nRun only these commands:`n`n${fence}powershell`n$($commands -join "`n")`n$fence`n"
    Write-Utf8 -Path (Join-Path $testRoot ".codex/orchestration/build/workers/$Id.md") -Content $content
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
    $initializedManifest = [System.IO.File]::ReadAllText((Join-Path $initializedRoot ".codex/orchestration/PROJECT.json"), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    Report-Test "Initializer copies maintained UTF-8 governance assets" ($initializedProjectRules -notmatch '^# Project Constraints' -and $initializedModuleRules -notmatch '^# Module Constraints')
    Report-Test "Initializer default allowed_roots match governance" ((@($initializedManifest.allowed_roots) -join '|') -eq 'src/|tests/|docs/')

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
    Report-Test "Schema v3 plan derives constraints and verification commands" ($validated.schema_version -eq 3 -and @($validated.workers[0].resolved_constraint_paths).Count -eq 2 -and @($validated.workers[0].resolved_verification_commands).Count -eq 1)

    $result = (& $runner -ProjectRoot $testRoot -TaskSlug "build" -FakeAgyPath $fakeAgy) | ConvertFrom-Json
    Report-Test "Independent implementers overlap before acceptor" ($result.result_status -eq "success" -and $result.actual_max_concurrency -eq 2 -and $result.worker_counts.success -eq 3 -and $result.terminal_execution_mode -eq "sandbox")
    Report-Test "All product changes are reported" ($result.product_audit.changed_file_count -eq 2 -and $result.product_audit.violation_count -eq 0)
    $changeManifest = [System.IO.File]::ReadAllText((Join-Path $testRoot $result.product_audit.change_manifest), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    $addedChanges = @($changeManifest.changes | Where-Object { $_.status -eq 'added' -and $_.reported -and $null -ne $_.after_sha256 -and $null -eq $_.before_sha256 })
    Report-Test "Change manifest records added files, hashes, and worker ownership" ($addedChanges.Count -eq 2 -and ((@($addedChanges.worker_id | Sort-Object) -join '|') -eq 'backend|frontend'))
    $firstRun = [string]$result.run_id
    $second = (& $runner -ProjectRoot $testRoot -TaskSlug "build" -FakeAgyPath $fakeAgy) | ConvertFrom-Json
    Report-Test "Every run uses a unique handoff directory" ($second.run_id -ne $firstRun -and $second.result_status -eq "success")

    $safeSettingsPath = Join-Path $testRoot "safe-antigravity-settings.json"
    $defaultCommandRules = @(
        "command(.\venv\Scripts\python.exe -B -m pytest -q tests\backend)",
        "command(.\venv\Scripts\python.exe -B -m pytest -q tests\frontend)",
        "command(.\venv\Scripts\python.exe -B -m pytest -q tests\acceptance)"
    )
    Write-Json -Path $safeSettingsPath -Value ([ordered]@{ permissions = [ordered]@{ allow = $defaultCommandRules } })
    $hostBackend = @{ sleep_ms=100; status="success"; forbid_sandbox=$true; changed_files=@() }
    $hostFrontend = @{ sleep_ms=100; status="success"; forbid_sandbox=$true; changed_files=@() }
    $hostAcceptance = @{ sleep_ms=100; status="success"; forbid_sandbox=$true; changed_files=@() }
    $hostPlan = New-Plan -BackendConfig $hostBackend -FrontendConfig $hostFrontend -AcceptanceConfig $hostAcceptance
    Write-Json -Path $planPath -Value $hostPlan
    $hostResult = (& $runner -ProjectRoot $testRoot -TaskSlug "build" -FakeAgyPath $fakeAgy -AllowWindowsHostCommands -TestPermissionSettingsPath $safeSettingsPath) | ConvertFrom-Json
    Report-Test "Explicit Windows Host mode omits sandbox" ($hostResult.result_status -eq "success" -and $hostResult.terminal_execution_mode -eq "windows-host-explicit")

    $runRoot = Join-Path $testRoot ".codex/orchestration/build/runs"
    $preflightCases = @(
        @{ name="Contract command not allowed"; backend=@{ sleep_ms=0; status="success"; verification_commands=@("git status") }; settings=$defaultCommandRules },
        @{ name="Path separator mismatch"; backend=@{ sleep_ms=0; status="success"; verification_commands=@(".\venv\Scripts\python.exe -B -m pytest -q tests/backend") }; settings=$defaultCommandRules },
        @{ name="Partial command coverage"; backend=$hostBackend; settings=@($defaultCommandRules[0], $defaultCommandRules[1]) }
    )
    $preflightRejected = 0
    foreach ($case in $preflightCases) {
        $casePlan = New-Plan -BackendConfig $case.backend -FrontendConfig $hostFrontend -AcceptanceConfig $hostAcceptance
        Write-Json -Path $planPath -Value $casePlan
        Write-Json -Path $safeSettingsPath -Value ([ordered]@{ permissions = [ordered]@{ allow = @($case.settings) } })
        $beforeRuns = @(Get-ChildItem -LiteralPath $runRoot -Directory).Count
        $diagnosticOk = $false
        try { & $runner -ProjectRoot $testRoot -TaskSlug "build" -FakeAgyPath $fakeAgy -AllowWindowsHostCommands -TestPermissionSettingsPath $safeSettingsPath | Out-Null }
        catch { $diagnosticOk = $_.Exception.Message -match '^contract-command-permission-missing:' }
        $afterRuns = @(Get-ChildItem -LiteralPath $runRoot -Directory).Count
        if ($diagnosticOk -and $beforeRuns -eq $afterRuns) { $preflightRejected++ }
    }
    Report-Test "Contract permission mismatches fail before run creation" ($preflightRejected -eq $preflightCases.Count)
    Write-Json -Path $safeSettingsPath -Value ([ordered]@{ permissions = [ordered]@{ allow = $defaultCommandRules } })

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

    $fence = '```'
    $validBackendContract = [System.IO.File]::ReadAllText((Join-Path $testRoot ".codex/orchestration/build/workers/backend.md"), [System.Text.Encoding]::UTF8)
    $invalidContracts = @(
        "# backend`n",
        ($validBackendContract + "`n## Verification`n`n${fence}powershell`ngit status`n$fence`n"),
        "# backend`n`n## Verification`n`n${fence}powershell`ngit status; git diff`n$fence`n",
        "# backend`n`n## Verification`n`n${fence}powershell`n`$env:MODE='test'`n$fence`n"
    )
    $invalidContractCount = 0
    foreach ($invalidContract in $invalidContracts) {
        $grammarPlan = New-Plan -BackendConfig $successBackend -FrontendConfig $successFrontend -AcceptanceConfig $successAcceptance
        Write-Json -Path $planPath -Value $grammarPlan
        Write-Utf8 -Path (Join-Path $testRoot ".codex/orchestration/build/workers/backend.md") -Content $invalidContract
        try { & $validator -ProjectRoot $testRoot -PlanPath $planPath -TaskSlug "build" | Out-Null } catch { $invalidContractCount++ }
    }
    Report-Test "Invalid Verification contract grammar fails validation" ($invalidContractCount -eq $invalidContracts.Count)

    $backendCommand = ".\venv\Scripts\python.exe -B -m pytest -q tests\backend"
    $secondBackendCommand = ".\venv\Scripts\python.exe -B -m pytest -q tests\backend\extra"
    $invalidCheckConfigs = @(
        @{ sleep_ms=0; status="success"; checks=@(@{command=$backendCommand;exit_code=0;result="passed"}) },
        @{ sleep_ms=0; status="success"; checks=@(@{command="git status";exit_code=0;result="passed";declared=$true}) },
        @{ sleep_ms=0; status="success"; checks=@(@{command=$backendCommand;exit_code=0;result="passed";declared=$true},@{command=$backendCommand;exit_code=0;result="passed";declared=$true}) },
        @{ sleep_ms=0; status="success"; checks=@(@{command=$backendCommand;exit_code=1;result="failed";declared=$true}) },
        @{ sleep_ms=0; status="success"; verification_commands=@($backendCommand,$secondBackendCommand); checks=@(@{command=$backendCommand;exit_code=0;result="passed";declared=$true}) }
    )
    $invalidChecksRejected = 0
    $undeclaredDiagnosticSafe = $false
    foreach ($invalidCheckConfig in $invalidCheckConfigs) {
        $checksPlan = New-Plan -BackendConfig $invalidCheckConfig -FrontendConfig @{sleep_ms=0;status="success"} -AcceptanceConfig @{sleep_ms=0;status="success"}
        Write-Json -Path $planPath -Value $checksPlan
        $checksResult = (& $runner -ProjectRoot $testRoot -TaskSlug "build" -FakeAgyPath $fakeAgy) | ConvertFrom-Json
        $checksBackend = @($checksResult.workers | Where-Object id -eq "backend")[0]
        if ($checksBackend.status -eq "failed" -and $checksBackend.diagnostics -contains "handoff-invalid") { $invalidChecksRejected++ }
        if (@($invalidCheckConfig.checks | Where-Object { $_.command -eq "git status" }).Count -gt 0) {
            $undeclaredDiagnosticSafe = (($checksResult | ConvertTo-Json -Depth 10 -Compress) -notmatch "git status")
        }
    }
    Report-Test "Malformed, undeclared, duplicate, failed, or incomplete checks are rejected" ($invalidChecksRejected -eq $invalidCheckConfigs.Count)
    Report-Test "Undeclared command failure keeps aggregate diagnostic safe" $undeclaredDiagnosticSafe

    Write-Utf8 -Path (Join-Path $testRoot "src/backend/existing.txt") -Content "before"
    Write-Utf8 -Path (Join-Path $testRoot "src/frontend/delete.txt") -Content "delete me"
    $manifestPlan = New-Plan -BackendConfig @{sleep_ms=0;status="success";changed_files=@("src/backend/existing.txt");write_files=@(@{path="src/backend/existing.txt";content="after"})} -FrontendConfig @{sleep_ms=0;status="success";changed_files=@("src/frontend/delete.txt");delete_files=@("src/frontend/delete.txt")} -AcceptanceConfig @{sleep_ms=0;status="success"}
    Write-Json -Path $planPath -Value $manifestPlan
    $manifestResult = (& $runner -ProjectRoot $testRoot -TaskSlug "build" -FakeAgyPath $fakeAgy) | ConvertFrom-Json
    $statusManifest = [System.IO.File]::ReadAllText((Join-Path $testRoot $manifestResult.product_audit.change_manifest), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    $modifiedEntry = @($statusManifest.changes | Where-Object path -eq "src/backend/existing.txt")[0]
    $deletedEntry = @($statusManifest.changes | Where-Object path -eq "src/frontend/delete.txt")[0]
    Report-Test "Change manifest distinguishes modified and deleted files" ($manifestResult.result_status -eq "success" -and $modifiedEntry.status -eq "modified" -and $null -ne $modifiedEntry.before_sha256 -and $null -ne $modifiedEntry.after_sha256 -and $deletedEntry.status -eq "deleted" -and $null -ne $deletedEntry.before_sha256 -and $null -eq $deletedEntry.after_sha256)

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
